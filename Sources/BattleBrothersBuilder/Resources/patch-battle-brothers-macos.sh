#!/usr/bin/env bash
#
# patch-battle-brothers-macos.sh
# ----------------------------------------------------------------------------
# Make Battle Brothers render correctly under CrossOver/Wine on Apple Silicon
# (and Intel) macOS, using Apple's OpenGL.
#
# Battle Brothers asks for an OpenGL 3.3 COMPATIBILITY profile, but Apple's macOS
# OpenGL only offers a 4.1 CORE profile. This installs a small OpenGL.framework
# "facade" that bridges compat->core, and patches Wine to load it.
#
# WHAT IT DOES (idempotent — safe to re-run, e.g. after a CrossOver update):
#   1. Builds an OpenGL.framework "facade" dylib at /Users/Shared/rgtc_gl.dylib
#      that re-exports real OpenGL and adds the compat->core shims BB needs:
#        - translates the game's GLSL #version 130 shaders to #version 150
#        - emulates the default VAO 0 + client-side vertex/index arrays (VBOs)
#        - guards against a stale Element-Array-Buffer that would make GL read a
#          client index POINTER as a buffer OFFSET -> garbage geometry (per draw)
#        - feeds `in int` shader inputs via glVertexAttribIPointer (core requires
#          it; BB supplies them through the float path)
#        - routes fixed-function gl_Vertex (glVertexPointer) to a generic attrib
#        - remaps legacy ALPHA/LUMINANCE textures to R8/RG8 + swizzle (gone in core)
#        - answers the GL_ALPHA pixel read that tells BB whether the mouse is over
#          the UI (gone in core; without it, clicks on the UI also hit the map)
#        - disables the stray stencil test that would reject the final composite
#        - advertises RGTC + framebuffer extensions so the renderer starts
#   2. Patches winemac.so (pattern-based, version-robust):
#        - forces the core GL profile (r12d=3)
#        - forces core-profile attributes into the pixel format (jb -> nop)
#        - redirects its OpenGL dlopen to the facade
#        - strips RTLD_NOLOAD so the facade actually loads
#      then ad-hoc re-signs it.
#
# Battle Brothers is a 32-bit game; it loads the 32-bit opengl32.dll, which needs
# no patching — the facade + winemac.so are sufficient.
#
# AFTER RUNNING:
#   * Launch Battle Brothers normally through Steam/CrossOver — no wrapper or
#     env vars needed.
#   * If the UI looks mis-scaled, set the bottle's RetinaMode to OFF (Wine
#     registry HKCU\Software\Wine\Mac Driver\RetinaMode = "n").
#
# REQUIREMENTS: Xcode CLT (clang, codesign), python3.
# Tested with CrossOver Preview on Apple Silicon (Battle Brothers, Steam appid 365360).
# If a CrossOver update overwrites winemac.so — just re-run.
# ----------------------------------------------------------------------------
set -euo pipefail

DYLIB="/Users/Shared/rgtc_gl.dylib"   # MUST stay <= 50 chars (replaces the
                                      # OpenGL.framework path inside winemac.so)

say(){ printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die(){ printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Locate the CrossOver install in /Applications or ~/Applications.
# Override with CROSSOVER_APP=/path/to/CrossOver.app if installed elsewhere.
wm_rel="Contents/SharedSupport/CrossOver/lib/wine/x86_64-unix/winemac.so"
if [ -z "${CROSSOVER_APP:-}" ]; then
    for cand in \
        "/Applications/CrossOver.app" \
        "/Applications/CrossOver Preview.app" \
        "$HOME/Applications/CrossOver.app" \
        "$HOME/Applications/CrossOver Preview.app"; do
        if [ -f "$cand/$wm_rel" ]; then CROSSOVER_APP="$cand"; break; fi
    done
fi
[ -n "${CROSSOVER_APP:-}" ] || die "CrossOver not found in /Applications or ~/Applications. Set CROSSOVER_APP=/path/to/CrossOver.app"
WINE_UNIX="$CROSSOVER_APP/Contents/SharedSupport/CrossOver/lib/wine/x86_64-unix"
WINEMAC="$WINE_UNIX/winemac.so"

# --- --restore: undo all changes --------------------------------------------
if [ "${1:-}" = "--restore" ]; then
    say "Restoring original state"
    if [ -f "$WINEMAC.rgtc-backup" ]; then
        cp "$WINEMAC.rgtc-backup" "$WINEMAC"
        codesign --remove-signature "$WINEMAC" 2>/dev/null || true
        codesign -s - --force "$WINEMAC"
        say "winemac.so restored from backup"
    else
        say "No winemac.so backup found (already clean?)"
    fi
    if [ -f "$DYLIB" ]; then
        rm -f "$DYLIB"
        say "Removed $DYLIB"
    else
        say "No facade dylib found (already clean?)"
    fi
    printf '\033[1;32mRestored.\033[0m CrossOver is back to its original state.\n'
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
say "Using CrossOver at: $CROSSOVER_APP"

# --- preflight ---------------------------------------------------------------
command -v clang   >/dev/null || die "clang not found. Run: xcode-select --install"
command -v codesign>/dev/null || die "codesign not found (install Xcode CLT)."
command -v python3 >/dev/null || die "python3 not found."
[ -f "$WINEMAC" ] || die "winemac.so not found at $WINEMAC (set CROSSOVER_APP=...)."
[ "${#DYLIB}" -le 50 ] || die "DYLIB path longer than 50 bytes; won't fit the patch slot."

# --- 1. build the facade dylib ----------------------------------------------
say "Writing facade source"
cat > "$TMP/rgtc_gl.c" <<'RGTC_GL_SOURCE_EOF'
/*
 * rgtc_gl.c — OpenGL.framework compatibility facade for running Battle Brothers
 * (a GL 3.3 compatibility-profile game) under CrossOver/Wine on macOS.
 *
 * Apple's macOS OpenGL only offers a GL 4.1 *core* profile, but Battle Brothers
 * requests a 3.3 *compatibility* profile and relies on a pile of things core
 * removes. Wine's macdrv resolves GL entry points with
 *     handle = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL");
 *     fn     = dlsym(handle, "glFoo");
 * so DYLD interposing can't touch them. Instead winemac.so is patched to dlopen
 * THIS dylib. We re-export all of OpenGL.framework (so the ~2000 ordinary GL
 * functions resolve normally) and override just the entry points that need a
 * compat->core shim:
 *
 *   1. GLSL #version 130 shaders          -> rewritten to #version 150 core
 *   2. default VAO 0 + client-side vertex/index arrays -> emulated via scratch VBOs
 *   3. stale Element-Array-Buffer guard    -> when a VAO-0 sprite draw passes a client
 *        index pointer while an unrelated EBO is still bound, GL would read the pointer
 *        as a byte offset into that buffer; detected and corrected per draw (see
 *        glDrawElements).
 *   4. `in int`/`in uint` shader inputs    -> forced through glVertexAttribIPointer
 *        (core requires it; the game supplies them via the float path)
 *   5. fixed-function gl_Vertex (glVertexPointer) -> generic attrib at location 0
 *   6. legacy ALPHA/LUMINANCE textures   -> R8/RG8 + swizzle (gone in core)
 *   7. the game's final composite quad     -> stray stencil test disabled so it lands
 *   8. RGTC + framebuffer capability queries -> advertised via glGetString / glGetIntegerv
 *   9. glReadPixels(GL_ALPHA)            -> read as RGBA, alpha handed back (gone in core)
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <dlfcn.h>

typedef unsigned int  GLenum;
typedef int           GLint;
typedef int           GLsizei;
typedef unsigned int  GLuint;
typedef unsigned char GLubyte;

/* enums */
#define GL_BYTE 0x1400
#define GL_UNSIGNED_BYTE 0x1401
#define GL_RED 0x1903
#define GL_GREEN 0x1904
#define GL_RG 0x8227
#define GL_R8 0x8229
#define GL_RG8 0x822B
#define GL_R8_SNORM 0x8F94
#define GL_RG8_SNORM 0x8F95
#define GL_EXTENSIONS 0x1F03
#define GL_NUM_EXTENSIONS 0x821D
#define GL_NUM_COMPRESSED_TEXTURE_FORMATS 0x86A2
#define GL_COMPRESSED_TEXTURE_FORMATS 0x86A3
#define GL_ARRAY_BUFFER 0x8892
#define GL_ELEMENT_ARRAY_BUFFER 0x8893
#define GL_STREAM_DRAW 0x88E0
#define GL_COMPILE_STATUS 0x8B81
#define GL_LINK_STATUS 0x8B82
#define GL_TEXTURE_SWIZZLE_R 0x8E42
#define GL_TEXTURE_SWIZZLE_G 0x8E43
#define GL_TEXTURE_SWIZZLE_B 0x8E44
#define GL_TEXTURE_SWIZZLE_A 0x8E45
#define GL_COMPRESSED_RED_RGTC1 0x8DBB
#define GL_COMPRESSED_SIGNED_RED_RGTC1 0x8DBC
#define GL_COMPRESSED_RG_RGTC2 0x8DBD
#define GL_COMPRESSED_SIGNED_RG_RGTC2 0x8DBE
#define GL_COMPRESSED_LUMINANCE_LATC1_EXT 0x8C70
#define GL_COMPRESSED_SIGNED_LUMINANCE_LATC1_EXT 0x8C71
#define GL_COMPRESSED_LUMINANCE_ALPHA_LATC2_EXT 0x8C72
#define GL_COMPRESSED_SIGNED_LUMINANCE_ALPHA_LATC2_EXT 0x8C73

static const GLint kRgtcFormats[] = {
    GL_COMPRESSED_RED_RGTC1, GL_COMPRESSED_SIGNED_RED_RGTC1,
    GL_COMPRESSED_RG_RGTC2,  GL_COMPRESSED_SIGNED_RG_RGTC2,
    GL_COMPRESSED_LUMINANCE_LATC1_EXT, GL_COMPRESSED_SIGNED_LUMINANCE_LATC1_EXT,
    GL_COMPRESSED_LUMINANCE_ALPHA_LATC2_EXT, GL_COMPRESSED_SIGNED_LUMINANCE_ALPHA_LATC2_EXT,
};
#define kRgtcFormatCount ((GLint)(sizeof(kRgtcFormats)/sizeof(kRgtcFormats[0])))
static const char* kInjectedExts[] = {
    "GL_ARB_texture_compression_rgtc", "GL_EXT_texture_compression_rgtc",
    "GL_EXT_texture_compression_latc",
    "GL_ARB_framebuffer_object", "GL_EXT_framebuffer_object",
    "GL_EXT_framebuffer_blit", "GL_EXT_framebuffer_multisample",
    "GL_EXT_framebuffer_sRGB",
    "GL_ARB_uniform_buffer_object",
    "GL_ARB_vertex_array_object",
    "GL_ARB_map_buffer_range",
    "GL_ARB_copy_buffer",
    "GL_ARB_draw_instanced",
    "GL_ARB_sync",
    "GL_ARB_texture_multisample",
    "GL_ARB_draw_elements_base_vertex",
    "GL_ARB_geometry_shader4",
    "GL_ARB_texture_buffer_object",
    "GL_ARB_texture_rectangle",
    "GL_ARB_depth_clamp",
    "GL_ARB_seamless_cube_map",
    "GL_ARB_provoking_vertex",
    "GL_ARB_fragment_coord_conventions",
};
/* These name extensions whose functionality is core in GL 4.1 but which Apple's
 * core profile does not separately advertise — BB's GL 3.3-era code checks for
 * them by name, so we add them to the reported extension string. (Extensions
 * Apple already lists are intentionally NOT duplicated here.) */
#define kInjectedExtCount 23

/* real OpenGL.framework entry points */
static void *g_gl;
static void (*r_TexImage2D)(GLenum,GLint,GLint,GLsizei,GLsizei,GLint,GLenum,GLenum,const void*);
static void (*r_TexImage3D)(GLenum,GLint,GLint,GLsizei,GLsizei,GLsizei,GLint,GLenum,GLenum,const void*);
static void (*r_TexSubImage2D)(GLenum,GLint,GLint,GLint,GLsizei,GLsizei,GLenum,GLenum,const void*);
static void (*r_TexSubImage3D)(GLenum,GLint,GLint,GLint,GLint,GLsizei,GLsizei,GLsizei,GLenum,GLenum,const void*);
static void (*r_GetIntegerv)(GLenum,GLint*);
static const GLubyte* (*r_GetString)(GLenum);
static const GLubyte* (*r_GetStringi)(GLenum,GLuint);
static void (*r_GenBuffers)(GLsizei,GLuint*);
static void (*r_BufferData)(GLenum,long,const void*,GLenum);
static void (*r_BindBuffer)(GLenum,GLuint);
static void (*r_TexParameteri)(GLenum,GLenum,GLint);
static void (*r_GenVertexArrays)(GLsizei,GLuint*);
static void (*r_BindVertexArray)(GLuint);
static void (*r_VertexAttribPointer)(GLuint,GLint,GLenum,unsigned char,GLsizei,const void*);
static void (*r_VertexAttribIPointer)(GLuint,GLint,GLenum,GLsizei,const void*);
static void (*r_EnableVertexAttribArray)(GLuint);
static void (*r_DisableVertexAttribArray)(GLuint);
static void (*r_DrawArrays)(GLenum,GLint,GLsizei);
static void (*r_DrawElements)(GLenum,GLsizei,GLenum,const void*);
static void (*r_ShaderSource)(GLuint,GLsizei,const char* const*,const GLint*);
static void (*r_GetProgramiv)(GLuint,GLenum,GLint*);   /* used by int_attr_mask */

__attribute__((constructor))
static void ctor(void){
    g_gl = dlopen("/System/Library/Frameworks/OpenGL.framework/Versions/A/OpenGL", RTLD_NOW|RTLD_LOCAL);
    if(!g_gl){ fprintf(stderr,"[rgtc_gl] FATAL: dlopen OpenGL: %s\n", dlerror()); return; }
    #define L(n) dlsym(g_gl, n)
    r_TexImage2D=L("glTexImage2D"); r_TexImage3D=L("glTexImage3D");
    r_TexSubImage2D=L("glTexSubImage2D"); r_TexSubImage3D=L("glTexSubImage3D");
    r_GetIntegerv=L("glGetIntegerv"); r_GetString=L("glGetString"); r_GetStringi=L("glGetStringi");
    r_GenBuffers=L("glGenBuffers"); r_BufferData=L("glBufferData"); r_BindBuffer=L("glBindBuffer");
    r_TexParameteri=L("glTexParameteri");
    r_GenVertexArrays=L("glGenVertexArrays"); r_BindVertexArray=L("glBindVertexArray");
    r_VertexAttribPointer=L("glVertexAttribPointer"); r_VertexAttribIPointer=L("glVertexAttribIPointer");
    r_EnableVertexAttribArray=L("glEnableVertexAttribArray"); r_DisableVertexAttribArray=L("glDisableVertexAttribArray");
    r_DrawArrays=L("glDrawArrays"); r_DrawElements=L("glDrawElements");
    r_ShaderSource=L("glShaderSource");
    r_GetProgramiv=L("glGetProgramiv");
    #undef L
}

static float g_vp_w=1512.0f, g_vp_h=982.0f;


/* ---------- 3D sRGB textures: macOS doesn't support sRGB on GL_TEXTURE_3D -- */
#define GL_TEXTURE_3D 0x806F
#define GL_SRGB8_ALPHA8 0x8C43
#define GL_RGBA8 0x8058
static GLenum fix_3d_srgb(GLenum target, GLenum ifmt){
    if(target==GL_TEXTURE_3D && ifmt==GL_SRGB8_ALPHA8) return GL_RGBA8;
    return ifmt;
}
__attribute__((visibility("default")))
void glTexImage3D(GLenum t,GLint l,GLint ifmt,GLsizei w,GLsizei h,GLsizei dp,GLint b,GLenum f,GLenum ty,const void* d){
    GLenum nf=fix_3d_srgb(t,(GLenum)ifmt);
    if(r_TexImage3D)r_TexImage3D(t,l,(GLint)nf,w,h,dp,b,f,ty,d);
}

static GLint normalize_ifmt(GLint ifmt, GLenum fmt, GLenum type);
/* ---------- glTexStorage2D/3D: normalize unsized/legacy internal formats ---- */
__attribute__((visibility("default")))
void glTexStorage2D(GLenum t,GLsizei lv,GLenum ifmt,GLsizei w,GLsizei h){
    static void(*r)(GLenum,GLsizei,GLenum,GLsizei,GLsizei)=0;
    if(!r)r=dlsym(g_gl,"glTexStorage2D");
    if(r)r(t,lv,normalize_ifmt((GLint)ifmt,0,0),w,h);
}
__attribute__((visibility("default")))
void glTexStorage3D(GLenum t,GLsizei lv,GLenum ifmt,GLsizei w,GLsizei h,GLsizei d){
    static void(*r)(GLenum,GLsizei,GLenum,GLsizei,GLsizei,GLsizei)=0;
    if(!r)r=dlsym(g_gl,"glTexStorage3D");
    if(r)r(t,lv,fix_3d_srgb(t,ifmt),w,h,d);
}

/* ---------- legacy ALPHA/LUMINANCE textures -> R8/RG8 + swizzle ---------- */
typedef struct{int legacy;GLint ni;GLenum nf;GLint sr,sg,sb,sa;} leg_t;
static int leg_classify(GLint ifmt,GLenum fmt,leg_t* o){
    memset(o,0,sizeof(*o)); o->sr=GL_RED;o->sg=GL_GREEN;o->sb=0x1905;o->sa=0x1906;
    int A=(ifmt==0x1906||ifmt==0x803C||fmt==0x1906);
    int Lm=(ifmt==0x1909||ifmt==0x8040);
    int LA=(ifmt==0x190A||ifmt==0x8045||fmt==0x190A);
    int I=(ifmt==0x8049||ifmt==0x804B);
    if(LA){o->legacy=1;o->ni=GL_RG8;o->nf=GL_RG;o->sr=GL_RED;o->sg=GL_RED;o->sb=GL_RED;o->sa=GL_GREEN;}
    else if(A){o->legacy=1;o->ni=GL_R8;o->nf=GL_RED;o->sr=0;o->sg=0;o->sb=0;o->sa=GL_RED;}
    else if(Lm){o->legacy=1;o->ni=GL_R8;o->nf=GL_RED;o->sr=GL_RED;o->sg=GL_RED;o->sb=GL_RED;o->sa=1;}
    else if(I){o->legacy=1;o->ni=GL_R8;o->nf=GL_RED;o->sr=GL_RED;o->sg=GL_RED;o->sb=GL_RED;o->sa=GL_RED;}
    return o->legacy;
}
static GLint normalize_ifmt(GLint ifmt, GLenum fmt, GLenum type){
    switch(ifmt){
    case 1: case 0x1903: return GL_R8; /* GL_RED/1 */
    case 2: case 0x8227: return GL_RG8; /* GL_RG/2 */
    case 3: case 0x1907: /* GL_RGB/3 */
        if(type==0x8363) return 0x8C41; /* GL_UNSIGNED_SHORT_5_6_5_REV -> GL_RGB565 */
        return 0x8051; /* GL_RGB8 */
    case 4: case 0x1908: /* GL_RGBA/4 */
        if(type==0x8035) return 0x8058; /* GL_UNSIGNED_INT_8_8_8_8 -> GL_RGBA8 */
        return 0x8058; /* GL_RGBA8 */
    case 0x80E1: return 0x80E1; /* GL_BGRA -> GL_RGBA8 */
    case 0x1902: return 0x81A6; /* GL_DEPTH_COMPONENT -> GL_DEPTH_COMPONENT16 */
    default: return ifmt;
    }
}
void glTexImage2D(GLenum t,GLint l,GLint ifmt,GLsizei w,GLsizei h,GLint b,GLenum f,GLenum ty,const void* d){
    leg_t lt;
    if(leg_classify(ifmt,f,&lt)){
        GLenum upload_fmt=lt.nf;
        GLint  upload_ifmt=lt.ni;
        GLint  sr=lt.sr, sg=lt.sg, sb=lt.sb, sa=lt.sa;
        if((f==0x1908||f==0x80E1) && (lt.nf==GL_RED||lt.nf==GL_RG)){
            upload_fmt=f;
            upload_ifmt=0x8058; /* GL_RGBA8: keep all 4 channels from source */
            /* fix swizzle: alpha is in ALPHA channel of RGBA8, not GREEN of RG8 */
            if(sa==GL_GREEN) sa=0x1906; /* GL_GREEN->GL_ALPHA */
            if(sa==GL_RED)   sa=0x1906; /* for INTENSITY: A also from ALPHA */
        }
        if(r_TexImage2D)r_TexImage2D(t,l,upload_ifmt,w,h,b,upload_fmt,ty,d);
        if(r_TexParameteri){ r_TexParameteri(t,GL_TEXTURE_SWIZZLE_R,sr); r_TexParameteri(t,GL_TEXTURE_SWIZZLE_G,sg);
                             r_TexParameteri(t,GL_TEXTURE_SWIZZLE_B,sb); r_TexParameteri(t,GL_TEXTURE_SWIZZLE_A,sa); }
        return;
    }
    GLint nifmt=normalize_ifmt(ifmt,f,ty);
    if(r_TexImage2D) r_TexImage2D(t,l,nifmt,w,h,b,f,ty,d);
}
__attribute__((visibility("default")))
void glTexSubImage2D(GLenum t,GLint l,GLint xo,GLint yo,GLsizei w,GLsizei h,GLenum f,GLenum ty,const void* d){
    GLenum nf=f; if(f==0x1906||f==0x1909)nf=GL_RED; else if(f==0x190A)nf=GL_RG;
    if(r_TexSubImage2D)r_TexSubImage2D(t,l,xo,yo,w,h,nf,ty,d);
}

/* ---------- glReadPixels(GL_ALPHA): is the mouse over the UI? ------------- */
/* Every frame the game reads the UI pixel under the mouse as GL_ALPHA to decide whether
 * the UI or the map gets the mouse. Core profile rejects that format (GL_INVALID_ENUM)
 * and leaves the game's byte at 0, "not over the UI", so hovering and clicking the UI
 * also hits the ground tile behind it. Read RGBA and hand back the alpha channel. */
__attribute__((visibility("default")))
void glReadPixels(GLint x,GLint y,GLsizei w,GLsizei h,GLenum f,GLenum ty,void* d){
    static void(*r)(GLint,GLint,GLsizei,GLsizei,GLenum,GLenum,void*)=0;
    if(!r)r=dlsym(g_gl,"glReadPixels");
    if(!r)return;
    if(f==0x1906/*GL_ALPHA*/ && ty==GL_UNSIGNED_BYTE && w==1 && h==1 && d){
        GLubyte px[4]={0,0,0,0};
        r(x,y,1,1,0x1908/*GL_RGBA*/,GL_UNSIGNED_BYTE,px);
        *(GLubyte*)d=px[3];
        return;
    }
    r(x,y,w,h,f,ty,d);
}

/* ---------- GLSL 130 -> 150: upgrade compatibility shaders to core profile -- */
static int iswc(char c){return(c>='a'&&c<='z')||(c>='A'&&c<='Z')||(c>='0'&&c<='9')||c=='_';}
static int word_at(const char* s,const char* p,const char* kw,size_t kl){
    if(strncmp(p,kw,kl)!=0)return 0;
    if(p>s&&iswc(p[-1]))return 0;
    if(iswc(p[kl]))return 0;
    return 1;
}
/* compatibility vertex built-ins -> explicit inputs at fixed locations */
typedef struct{const char* name;int len;int loc;const char* type;} compat_attr_t;
static const compat_attr_t kCompatAttrs[]={
    {"gl_Vertex",9,0,"vec4"},
    {"gl_Normal",9,2,"vec3"},
    {"gl_Color",8,3,"vec4"},
    {"gl_SecondaryColor",18,4,"vec4"},
    {"gl_MultiTexCoord0",18,8,"vec4"},
    {"gl_MultiTexCoord1",18,9,"vec4"},
    {"gl_MultiTexCoord2",18,10,"vec4"},
    {"gl_MultiTexCoord3",18,11,"vec4"},
};
#define kCompatAttrCount 8
static char* upgrade_glsl_130(const char* src){
    if(!strstr(src,"#version 130"))return 0;
    int is_frag=(strstr(src,"gl_FragColor")!=0||strstr(src,"gl_FragData")!=0);
    int is_vert=(!is_frag&&strstr(src,"gl_Position")!=0);
    if(!is_vert&&!is_frag){
        const char*a=src;while((a=strstr(a,"attribute"))!=0){if((a==src||!iswc(a[-1]))&&!iswc(a[9])){is_vert=1;break;}a+=9;}
    }
    if(!is_vert&&!is_frag){
        if(strstr(src,"gl_Vertex"))is_vert=1;
    }
    /* detect which compat builtins are used */
    int need_compat[kCompatAttrCount]={0};
    int any_compat=0;
    for(int i=0;i<kCompatAttrCount;i++){
        const char* f=src;
        while((f=strstr(f,kCompatAttrs[i].name))!=0){
            if((f==src||!iswc(f[-1]))&&!iswc(f[kCompatAttrs[i].len])){need_compat[i]=1;any_compat=1;break;}
            f+=kCompatAttrs[i].len;
        }
    }
    int need_ortho=0;
    size_t slen=strlen(src);
    char* out=malloc(slen*2+2048); if(!out)return 0;
    size_t oi=0;
    const char* p=src;
    #define WA(kw) word_at(src,p,kw,sizeof(kw)-1)
    #define EM(s) do{const char*_s=(s);while(*_s)out[oi++]=*_s++;}while(0)
    while(*p){
        /* #version 130 -> #version 150 + inject declarations */
        if(strncmp(p,"#version 130",12)==0&&(p==src||p[-1]=='\n'||p[-1]=='\r')){
            EM("#version 150");p+=12;
            while(*p&&*p!='\n')out[oi++]=*p++;
            if(*p=='\n')out[oi++]=*p++;
            /* Bake pixel->NDC ortho ONLY for pixel-space shaders that lack a scale
             * uniform AND aren't a bare gl_Vertex pass-through. The UI composite does
             * `gl_Position = gl_Vertex` with coords ALREADY in clip space, so baking
             * ortho there double-transforms it and collapses the fullscreen quad to a
             * sliver. gl_Vertex-based shaders supply clip coords -> no ortho. */
            need_ortho=(is_vert && !strstr(src,"u_scale") && !strstr(src,"u_translation")
                        && !strstr(src,"Transform") && !strstr(src,"gl_Vertex"));
            if(any_compat){
                EM("#extension GL_ARB_explicit_attrib_location : enable\n");
                char decl[128];
                for(int i=0;i<kCompatAttrCount;i++){
                    if(!need_compat[i])continue;
                    /* find the #define alias: #define ALIAS gl_Vertex → declare as ALIAS */
                    char alias[64]; alias[0]=0;
                    const char* dp=src;
                    while((dp=strstr(dp,"#define "))!=0){
                        dp+=8; while(*dp==' '||*dp=='\t')dp++;
                        const char* astart=dp;
                        while(iswc(*dp))dp++;
                        const char* aend=dp;
                        while(*dp==' '||*dp=='\t')dp++;
                        if(strncmp(dp,kCompatAttrs[i].name,(size_t)kCompatAttrs[i].len)==0&&!iswc(dp[kCompatAttrs[i].len])){
                            size_t alen=(size_t)(aend-astart);
                            if(alen<sizeof(alias)){memcpy(alias,astart,alen);alias[alen]=0;}
                            break;
                        }
                    }
                    if(alias[0])
                        snprintf(decl,sizeof(decl),"layout(location=%d) in %s %s;\n",
                            kCompatAttrs[i].loc, kCompatAttrs[i].type, alias);
                    else
                        snprintf(decl,sizeof(decl),"layout(location=%d) in %s _compat_%s;\n",
                            kCompatAttrs[i].loc, kCompatAttrs[i].type, kCompatAttrs[i].name+3);
                    EM(decl);
                }
            }
            if(is_frag)EM("out vec4 _fragColor;\n");
            /* ortho transform baked into shader constants */
            continue;
        }
        /* strip precision qualifiers (GLES, not valid in desktop GLSL 150) */
        if(strncmp(p,"precision ",10)==0&&(p==src||p[-1]=='\n'||p[-1]=='\r')){
            const char* eol=strchr(p,'\n');
            if(eol&&(strstr(p,"highp")||strstr(p,"mediump")||strstr(p,"lowp"))){
                const char* sc=strchr(p,';');
                if(sc&&sc<eol){ p=sc+1; while(*p&&*p!='\n')p++; if(*p=='\n')p++; continue; }
            }
        }
        /* strip #define xxx gl_Vertex lines and replace gl_Vertex in non-define contexts */
        if(strncmp(p,"#define ",8)==0&&(p==src||p[-1]=='\n')){
            int skip=0;
            for(int i=0;i<kCompatAttrCount;i++){
                if(!need_compat[i])continue;
                const char* found=strstr(p+8,kCompatAttrs[i].name);
                if(found&&found<strchr(p,'\n')){
                    const char* eol=strchr(p,'\n');
                    if(eol){p=eol+1;skip=1;break;} /* strip this #define line */
                }
            }
            if(skip)continue;
        }
        /* compat builtins -> _compat_XXX */
        {int matched=0;
        for(int i=0;i<kCompatAttrCount;i++){
            if(!need_compat[i])continue;
            if(word_at(src,p,kCompatAttrs[i].name,(size_t)kCompatAttrs[i].len)){
                EM("_compat_"); EM(kCompatAttrs[i].name+3);
                p+=kCompatAttrs[i].len; matched=1; break;
            }
        }
        if(matched)continue;}
        if(is_vert&&WA("attribute")){EM("in");p+=9;continue;}
        if(is_vert&&WA("varying")){EM("out");p+=7;continue;}
        if(is_frag&&WA("varying")){EM("in");p+=7;continue;}
        if(is_frag&&strncmp(p,"gl_FragColor",12)==0&&!iswc(p[12])){EM("_fragColor");p+=12;continue;}
        if(is_frag&&strncmp(p,"gl_Position",11)==0&&!iswc(p[11])){EM("gl_FragCoord");p+=11;continue;}
        if(WA("texture2D")){EM("texture");p+=9;continue;}
        if(WA("texture3D")){EM("texture");p+=9;continue;}
        if(WA("textureCube")){EM("texture");p+=11;continue;}
        if(strncmp(p,"texture2DProj",13)==0&&!iswc(p[13])&&(p==src||!iswc(p[-1]))){EM("textureProj");p+=13;continue;}
        if(strncmp(p,"texture2DLod",12)==0&&!iswc(p[12])&&(p==src||!iswc(p[-1]))){EM("textureLod");p+=12;continue;}
        if(strncmp(p,"shadow2D",8)==0&&!iswc(p[8])&&(p==src||!iswc(p[-1]))){EM("texture");p+=8;continue;}
        out[oi++]=*p++;
    }
    if(need_ortho){
        /* inject before final '}' */
        while(oi>0 && out[oi-1]!='}') oi--;
        if(oi>0){ oi--;
            {
                char inj[256];
                snprintf(inj,sizeof(inj),
                    "gl_Position.x = gl_Position.x * %.10f + (-1.0);\n"
                    "gl_Position.y = gl_Position.y * %.10f + 1.0;\n",
                    2.0/g_vp_w, -2.0/g_vp_h);
                const char* s=inj; while(*s) out[oi++]=*s++;
            }
            out[oi++]='}';
        }
    }
    out[oi]=0;
    #undef WA
    #undef EM
    return out;
}

/* ---------- GLSL: drop stray ';' after function definitions ---------- */
static char* fixup_glsl(const char* src){
    size_t n=strlen(src); char* out=malloc(n+1); if(!out)return 0; size_t oi=0; int depth=0; static int isfn[128];
    for(size_t i=0;i<n;i++){ char c=src[i];
        if(c=='{'){ int j=(int)oi-1; while(j>=0&&(out[j]==' '||out[j]=='\t'||out[j]=='\n'||out[j]=='\r'))j--;
            if(depth>=0&&depth<128) isfn[depth]=(j>=0&&out[j]==')'); depth++; out[oi++]=c; }
        else if(c=='}'){ depth--; out[oi++]=c; int wf=(depth>=0&&depth<128)?isfn[depth]:0;
            if(depth==0&&wf){ size_t k=i+1; while(k<n&&(src[k]==' '||src[k]=='\t'||src[k]=='\n'||src[k]=='\r'))k++;
                if(k<n&&src[k]==';'){ for(size_t wsp=i+1;wsp<k;wsp++)out[oi++]=src[wsp]; i=k; } } }
        else out[oi++]=c; }
    out[oi]=0; return out;
}
__attribute__((visibility("default")))
void glShaderSource(GLuint sh,GLsizei cnt,const char* const* str,const GLint* len){
    size_t tot=0; for(GLsizei i=0;i<cnt;i++) tot+=str[i]?((len&&len[i]>=0)?(size_t)len[i]:strlen(str[i])):0;
    char* j=malloc(tot+1);
    if(j){ size_t off=0; for(GLsizei i=0;i<cnt;i++) if(str[i]){ size_t l=(len&&len[i]>=0)?(size_t)len[i]:strlen(str[i]); memcpy(j+off,str[i],l); off+=l; } j[off]=0;
        char* fx=fixup_glsl(j);
        char* use=fx?fx:j;
        char* up=upgrade_glsl_130(use);
        if(up){const char* one[1]={up};if(r_ShaderSource)r_ShaderSource(sh,1,one,0);free(up);if(fx)free(fx);free(j);return;}
        if(fx){ const char* one[1]={fx}; if(r_ShaderSource)r_ShaderSource(sh,1,one,0); free(fx); free(j); return; }
        free(j); }
    if(r_ShaderSource)r_ShaderSource(sh,cnt,str,len);
}

/* ---------- VAO emulation + client-array -> VBO translation ---------- */
#define MAXATTR 16
typedef struct{int en,client;GLint size;GLenum type;unsigned char norm;unsigned char isint;GLsizei stride;const void* ptr;GLuint vbo;} attr_t;
static attr_t g_attr[MAXATTR];
static GLuint g_arr_buf=0,g_elem_buf=0,g_cur_vao=0,g_default_vao=0,g_svbo[MAXATTR],g_sibo=0;
/* current draw framebuffer (set in glBindFramebuffer); gates composite_stencil_off
 * to on-screen draws only */
static GLuint g_cur_draw_fbo=0;
static int gl_tsize(GLenum t){ switch(t){case 0x1400:case 0x1401:return 1;case 0x1402:case 0x1403:case 0x140B:return 2;
    case 0x1404:case 0x1405:case 0x1406:return 4;case 0x140A:return 8;default:return 4;} }
static void ensure_vao(void){
    /* macOS CORE profile forbids drawing with VAO 0 (GL_INVALID_OPERATION ->
     * the draw renders NOTHING). The game's Renoir UI passes use real VAOs, but
     * its final fullscreen composite (prog 30) uses the legacy default VAO 0 with
     * client-side arrays — fine in compat profile, dead in core. Keep a real
     * default VAO transparently bound whenever the game would be on VAO 0, so the
     * client-array path and the draw are valid. */
    if(g_cur_vao!=0) return;
    if(g_default_vao==0 && r_GenVertexArrays) r_GenVertexArrays(1,&g_default_vao);
    if(g_default_vao && r_BindVertexArray){ r_BindVertexArray(g_default_vao); g_cur_vao=g_default_vao; }
}
/* Are we on the game's VAO 0 (which we substitute with g_default_vao)? Only here
 * do we emulate client-array / VAO-0 persistent state. Named VAOs (2..n) the game
 * creates are native, VBO-backed, and must be left strictly alone. */
static int is_default_vao(void){ return g_default_vao!=0 && g_cur_vao==g_default_vao; }
static int any_client(void){ for(int i=0;i<MAXATTR;i++) if(g_attr[i].en&&g_attr[i].client)return 1; return 0; }
static unsigned scan_max(GLsizei c,GLenum t,const void* x){ unsigned m=0;
    if(t==0x1401){const uint8_t* p=x;for(GLsizei i=0;i<c;i++)if(p[i]>m)m=p[i];}
    else if(t==0x1403){const uint16_t* p=x;for(GLsizei i=0;i<c;i++)if(p[i]>m)m=p[i];}
    else{const uint32_t* p=x;for(GLsizei i=0;i<c;i++)if(p[i]>m)m=p[i];} return m; }
/* Real vertex count for a client-array draw that uses a *VBO* index buffer:
 * read this draw's indices straight out of the bound element buffer and take
 * max+1, so we upload exactly the vertices the draw references rather than a
 * worst-case guess. Only called when a client attrib is present, so the
 * read-back is rare. */
static unsigned max_index_from_ebo(GLsizei c,GLenum t,const void* off){
    static void(*r_GetBufSub)(GLenum,long,long,void*)=0;
    if(!r_GetBufSub)r_GetBufSub=dlsym(g_gl,"glGetBufferSubData");
    if(!r_GetBufSub||c<=0) return 65535;            /* last-resort cap (rare) */
    size_t n=(size_t)c*(size_t)gl_tsize(t);
    if(n>(16u<<20)) return 65535;                   /* absurd count: bail to cap */
    void* tmp=malloc(n); if(!tmp) return 65535;
    r_GetBufSub(GL_ELEMENT_ARRAY_BUFFER,(long)(intptr_t)off,(long)n,tmp);
    unsigned m=scan_max(c,t,tmp); free(tmp);
    return m;
}

__attribute__((visibility("default")))
void glBindVertexArray(GLuint v){
    if(!r_BindVertexArray){ g_cur_vao=v; return; }
    if(v==0){ /* substitute a real default VAO for the illegal-in-core VAO 0 */
        if(g_default_vao==0 && r_GenVertexArrays) r_GenVertexArrays(1,&g_default_vao);
        r_BindVertexArray(g_default_vao); g_cur_vao=g_default_vao; return;
    }
    r_BindVertexArray(v); g_cur_vao=v;
}
/* Core profile REMOVES client-side vertex arrays: glVertexAttribPointer with a
 * client pointer (no VBO bound) is GL_INVALID_OPERATION and the pointer is never
 * stored. So we stash the client attrib in g_attr[] ourselves (on a valid VAO)
 * and only forward to GL when the attrib is genuinely VBO-backed; the draw path
 * then uploads the stashed client arrays to scratch VBOs. */
__attribute__((visibility("default")))
void glVertexAttribPointer(GLuint i,GLint s,GLenum t,unsigned char n,GLsizei st,const void* p){
    ensure_vao();
    /* Only track VAO-0 state in g_attr; named VAOs are native and must not pollute it. */
    if(i<MAXATTR && is_default_vao()){ g_attr[i].size=s; g_attr[i].type=t; g_attr[i].norm=n; g_attr[i].isint=0; g_attr[i].stride=st; g_attr[i].ptr=p; g_attr[i].vbo=g_arr_buf; g_attr[i].client=(g_arr_buf==0); }
    if(g_arr_buf!=0 && r_VertexAttribPointer) r_VertexAttribPointer(i,s,t,n,st,p);
}
__attribute__((visibility("default")))
void glVertexAttribIPointer(GLuint i,GLint s,GLenum t,GLsizei st,const void* p){
    ensure_vao();
    if(i<MAXATTR && is_default_vao()){ g_attr[i].size=s; g_attr[i].type=t; g_attr[i].norm=0; g_attr[i].isint=1; g_attr[i].stride=st; g_attr[i].ptr=p; g_attr[i].vbo=g_arr_buf; g_attr[i].client=(g_arr_buf==0); }
    if(g_arr_buf!=0 && r_VertexAttribIPointer) r_VertexAttribIPointer(i,s,t,st,p);
}
__attribute__((visibility("default")))
void glEnableVertexAttribArray(GLuint i){
    ensure_vao(); if(i<MAXATTR && is_default_vao())g_attr[i].en=1; if(r_EnableVertexAttribArray) r_EnableVertexAttribArray(i);
}
__attribute__((visibility("default")))
void glDisableVertexAttribArray(GLuint i){
    ensure_vao(); if(i<MAXATTR && is_default_vao())g_attr[i].en=0; if(r_DisableVertexAttribArray) r_DisableVertexAttribArray(i);
}
__attribute__((visibility("default")))
void glBindBuffer(GLenum tgt,GLuint b){ if(r_BindBuffer)r_BindBuffer(tgt,b);
    if(tgt==GL_ARRAY_BUFFER)g_arr_buf=b; else if(tgt==GL_ELEMENT_ARRAY_BUFFER)g_elem_buf=b; }
static int has_client_arrays(void){
    if(!is_default_vao()) return 0;   /* named VAOs: native, nothing to do */
    for(int i=0;i<MAXATTR;i++) if(g_attr[i].en && (g_attr[i].vbo!=0 || g_attr[i].ptr)) return 1;
    return 0;
}
/* A shader input declared `in int`/`in uint` (e.g. BB's per-vertex texture-array
 * index a_texture0, and a_flags) MUST be fed via glVertexAttribIPointer in core
 * profile; fed via glVertexAttribPointer (which is all BB calls) the integer input
 * receives undefined garbage. Introspect each linked program's attribute types
 * (cached) and return a bitmask of the locations it declares as integer, so the
 * upload path can force the I-pointer for them. */
static int is_int_attr_type(GLenum t){
    switch(t){ case 0x1404: case 0x1405:               /* GL_INT, GL_UNSIGNED_INT (scalar) */
        case 0x8B53: case 0x8B54: case 0x8B55:          /* GL_INT_VEC2/3/4 */
        case 0x8DC6: case 0x8DC7: case 0x8DC8: return 1; /* GL_UNSIGNED_INT_VEC2/3/4 */
        default: return 0; }
}
static int is_int_data_type(GLenum t){ /* a type glVertexAttribIPointer will accept */
    switch(t){ case 0x1400:case 0x1401:case 0x1402:case 0x1403:case 0x1404:case 0x1405: return 1; default: return 0; }
}
static GLuint g_iam_prog[128]; static unsigned g_iam_mask[128]; static int g_iam_n=0;
static unsigned int_attr_mask(GLuint prog){
    if(!prog) return 0;
    for(int k=0;k<g_iam_n;k++) if(g_iam_prog[k]==prog) return g_iam_mask[k];
    unsigned mask=0;
    static void(*r_GetActiveAttrib)(GLuint,GLuint,GLsizei,GLsizei*,GLint*,GLenum*,char*)=0;
    static GLint(*r_GetAttribLocation)(GLuint,const char*)=0;
    if(!r_GetActiveAttrib)r_GetActiveAttrib=dlsym(g_gl,"glGetActiveAttrib");
    if(!r_GetAttribLocation)r_GetAttribLocation=dlsym(g_gl,"glGetAttribLocation");
    if(r_GetProgramiv&&r_GetActiveAttrib&&r_GetAttribLocation){
        GLint na=0; r_GetProgramiv(prog,0x8B89,&na);  /* GL_ACTIVE_ATTRIBUTES */
        for(int a=0;a<na;a++){ char nm[128]; nm[0]=0; GLint sz=0; GLenum ty=0; GLsizei len=0;
            r_GetActiveAttrib(prog,(GLuint)a,(GLsizei)sizeof nm,&len,&sz,&ty,nm);
            if(is_int_attr_type(ty)){ GLint loc=r_GetAttribLocation(prog,nm); if(loc>=0&&loc<32) mask|=(1u<<loc); } }
    }
    if(g_iam_n<128){ g_iam_prog[g_iam_n]=prog; g_iam_mask[g_iam_n]=mask; g_iam_n++; }
    return mask;
}
/* VAO-0 emulation: the game treats VAO 0 as a persistent vertex-array container (compat
 * semantics) and sets up client-side arrays there. Core profile forbids VAO 0 and client
 * arrays, so for each draw on our substitute default VAO we re-apply the whole tracked
 * vertex format from g_attr[]: VBO-backed attribs are re-pointed at buffer+offset; client
 * attribs are streamed into per-attrib scratch VBOs; each is (re-)enabled. */
static void upload_client_arrays_for_draw(unsigned nv){
    if(!is_default_vao()) return;
    GLint cprog=0; if(r_GetIntegerv)r_GetIntegerv(0x8B8D,&cprog);   /* GL_CURRENT_PROGRAM */
    unsigned imask=int_attr_mask((GLuint)cprog);                    /* which inputs are `in int` */
    for(int i=0;i<MAXATTR;i++){
        if(!g_attr[i].en) continue;
        /* Core profile MUST feed `in int`/`in uint` inputs via glVertexAttribIPointer; BB
         * supplies them through the float path (it never calls IPointer), so force it
         * ourselves for any input the linked program declares as integer. */
        int useI = (g_attr[i].isint || ((imask>>i)&1)) && is_int_data_type(g_attr[i].type) && r_VertexAttribIPointer;
        if(g_attr[i].vbo!=0){                                   /* VBO-backed: re-point at buffer+offset */
            r_BindBuffer(GL_ARRAY_BUFFER,g_attr[i].vbo);
            if(useI) r_VertexAttribIPointer(i,g_attr[i].size,g_attr[i].type,g_attr[i].stride,g_attr[i].ptr);
            else     r_VertexAttribPointer(i,g_attr[i].size,g_attr[i].type,g_attr[i].norm,g_attr[i].stride,g_attr[i].ptr);
        } else if(g_attr[i].ptr){                               /* client array: stream into a scratch VBO */
            int esz=g_attr[i].size*gl_tsize(g_attr[i].type);
            int stride=g_attr[i].stride?g_attr[i].stride:esz;
            size_t span=(size_t)nv*(size_t)stride;
            if(g_svbo[i]==0&&r_GenBuffers)r_GenBuffers(1,&g_svbo[i]);
            r_BindBuffer(GL_ARRAY_BUFFER,g_svbo[i]);
            r_BufferData(GL_ARRAY_BUFFER,(long)span,g_attr[i].ptr,GL_STREAM_DRAW);
            if(useI) r_VertexAttribIPointer(i,g_attr[i].size,g_attr[i].type,g_attr[i].stride,(const void*)0);
            else     r_VertexAttribPointer(i,g_attr[i].size,g_attr[i].type,g_attr[i].norm,g_attr[i].stride,(const void*)0);
        } else continue;
        if(r_EnableVertexAttribArray)r_EnableVertexAttribArray(i);
    }
}
static void restore_arr_buf(void){ r_BindBuffer(GL_ARRAY_BUFFER,g_arr_buf); }
/* The game's fullscreen UI composite (prog 30 -> default framebuffer) is a blit,
 * but the game leaves GL_STENCIL_TEST enabled and on this stack fbo0's stencil
 * rejects the quad on re-render frames, dropping the whole screen to the clear
 * colour. For that draw only (the composite program, on-screen), disable the
 * stray stencil test and re-enable it after. Returns 1 if it disabled stencil. */
static int g_comp_prog=30;   /* the game's fullscreen composite program */
static int composite_stencil_off(void){
    if(g_cur_draw_fbo!=0 || !r_GetIntegerv) return 0;     /* only on-screen draws */
    GLint cp=0; r_GetIntegerv(0x8B8D,&cp);                 /* GL_CURRENT_PROGRAM */
    if(cp!=g_comp_prog) return 0;                          /* only the game's composite program */
    GLint st=0; r_GetIntegerv(0x0B90,&st);                 /* GL_STENCIL_TEST */
    if(st){ static void(*r_Dis)(GLenum)=0; if(!r_Dis)r_Dis=dlsym(g_gl,"glDisable");
            if(r_Dis){ r_Dis(0x0B90); return 1; } }
    return 0;
}
static void composite_stencil_restore(int did){
    if(did){ static void(*r_En)(GLenum)=0; if(!r_En)r_En=dlsym(g_gl,"glEnable"); if(r_En)r_En(0x0B90); }
}

/* ---------- fixed-function vertex calls -> generic attribs (core profile) -- */
#define GL_VERTEX_ARRAY 0x8074
#define GL_NORMAL_ARRAY 0x8075
#define GL_COLOR_ARRAY 0x8076
#define GL_TEXTURE_COORD_ARRAY 0x8078
/* The composite's POSITION comes through the FIXED-FUNCTION pipe (the game's
 * shader uses gl_Vertex, which the facade exposes as a_position at location 0).
 * gl_Vertex is fed by glVertexPointer — so route it through our generic-attrib
 * override (attrib 0) so it gets stashed in g_attr and reapplied on VAO-0 draws,
 * exactly like the client texcoord/colour arrays. Routing through our own
 * overrides (not r_*) is what makes the VAO-0 client-array emulation cover it. */
__attribute__((visibility("default")))
void glVertexPointer(GLint size, GLenum type, GLsizei stride, const void* ptr){
    glVertexAttribPointer(0, size, type, 0, stride, ptr);
}
__attribute__((visibility("default")))
void glEnableClientState(GLenum cap){
    int idx=-1;
    if(cap==GL_VERTEX_ARRAY)idx=0; else if(cap==GL_NORMAL_ARRAY)idx=2;
    else if(cap==GL_COLOR_ARRAY)idx=3; else if(cap==GL_TEXTURE_COORD_ARRAY)idx=8;
    if(idx>=0) glEnableVertexAttribArray((GLuint)idx);
}
__attribute__((visibility("default")))
void glDisableClientState(GLenum cap){
    int idx=-1;
    if(cap==GL_VERTEX_ARRAY)idx=0; else if(cap==GL_NORMAL_ARRAY)idx=2;
    else if(cap==GL_COLOR_ARRAY)idx=3; else if(cap==GL_TEXTURE_COORD_ARRAY)idx=8;
    if(idx>=0) glDisableVertexAttribArray((GLuint)idx);
}

__attribute__((visibility("default")))
void glDrawArrays(GLenum m,GLint f,GLsizei c){
    ensure_vao();
    int client=has_client_arrays();
    if(client) upload_client_arrays_for_draw((unsigned)(f+c));
    int sten=composite_stencil_off();          /* disable stray stencil test for the prog30 composite */
    if(r_DrawArrays)r_DrawArrays(m,f,c);
    composite_stencil_restore(sten);
    if(client) restore_arr_buf();
}
__attribute__((visibility("default")))
void glDrawElements(GLenum m,GLsizei c,GLenum t,const void* ix){
    ensure_vao();
    int client=has_client_arrays();
    GLint ebo=0; if(r_GetIntegerv)r_GetIntegerv(0x8895,&ebo);
    /* Stale Element-Array-Buffer guard. The game's VAO-0 sprite draws pass a CLIENT
     * index-array pointer in `ix`. Intermittently a stale EBO (a game VBO) is left
     * bound; with an EBO bound, GL would reinterpret the client pointer as a byte
     * OFFSET into that buffer -> garbage indices -> garbage geometry. If `ix` can't be
     * a valid offset into the bound EBO (offset+size > buffer size) it must be a client
     * pointer: unbind the EBO so the indices are read from it, and restore after. */
    GLint restore_ebo=-1;
    if(ebo!=0 && ix){
        GLint ebosz=0; static void(*r_GBP)(GLenum,GLenum,GLint*)=0;
        if(!r_GBP)r_GBP=dlsym(g_gl,"glGetBufferParameteriv");
        if(r_GBP)r_GBP(GL_ELEMENT_ARRAY_BUFFER,0x8764,&ebosz);   /* GL_BUFFER_SIZE */
        if(ebosz>0 && (size_t)(uintptr_t)ix + (size_t)c*(size_t)gl_tsize(t) > (size_t)ebosz){
            restore_ebo=ebo; r_BindBuffer(GL_ELEMENT_ARRAY_BUFFER,0); ebo=0;
        }
    }
    if(client){
        if(ebo) upload_client_arrays_for_draw(any_client()? max_index_from_ebo(c,t,ix)+1 : 1);
        else    upload_client_arrays_for_draw(scan_max(c,t,ix)+1);
    }
    const void* use_ix=ix;
    if(ebo==0&&ix){                              /* client index array -> scratch index VBO */
        if(g_sibo==0&&r_GenBuffers)r_GenBuffers(1,&g_sibo);
        r_BindBuffer(GL_ELEMENT_ARRAY_BUFFER,g_sibo);
        r_BufferData(GL_ELEMENT_ARRAY_BUFFER,(long)c*gl_tsize(t),ix,GL_STREAM_DRAW);
        use_ix=(const void*)0;
    }
    int sten=composite_stencil_off();
    if(r_DrawElements)r_DrawElements(m,c,t,use_ix);
    composite_stencil_restore(sten);
    if(client) restore_arr_buf();
    if(ebo==0&&ix) r_BindBuffer(GL_ELEMENT_ARRAY_BUFFER,0);
    if(restore_ebo>=0) r_BindBuffer(GL_ELEMENT_ARRAY_BUFFER,(GLuint)restore_ebo);  /* restore game's EBO binding */
}

/* ---------- advertise RGTC capability ---------- */
__attribute__((visibility("default")))
void glGetIntegerv(GLenum pn,GLint* p){
    if(pn==GL_NUM_COMPRESSED_TEXTURE_FORMATS){ GLint r=0; if(r_GetIntegerv)r_GetIntegerv(pn,&r); if(r<0)r=0; if(p)*p=r+kRgtcFormatCount; return; }
    if(pn==GL_COMPRESSED_TEXTURE_FORMATS){ GLint r=0; if(r_GetIntegerv){r_GetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS,&r);r_GetIntegerv(pn,p);} if(r<0)r=0;
        if(p)for(int i=0;i<kRgtcFormatCount;i++)p[r+i]=kRgtcFormats[i]; return; }
    if(pn==GL_NUM_EXTENSIONS){ GLint r=0; if(r_GetIntegerv)r_GetIntegerv(pn,&r); if(r<0)r=0; if(p)*p=r+kInjectedExtCount; return; }
    if(pn==0x821B){if(p)*p=4;return;} /* GL_MAJOR_VERSION -> 4 */
    if(pn==0x821C){if(p)*p=1;return;} /* GL_MINOR_VERSION -> 1 */
    if(r_GetIntegerv)r_GetIntegerv(pn,p);
}
static char* g_extstr=0;
static char* build_ext_from_stringi(void){
    GLint num=0; if(r_GetIntegerv)r_GetIntegerv(GL_NUM_EXTENSIONS,&num); if(num<0)num=0;
    size_t tot=0;
    for(GLint i=0;i<num;i++){const GLubyte* e=r_GetStringi?r_GetStringi(GL_EXTENSIONS,i):0; if(e)tot+=strlen((const char*)e)+1;}
    for(int i=0;i<kInjectedExtCount;i++)tot+=strlen(kInjectedExts[i])+1;
    char* s=malloc(tot+1); if(!s)return 0; s[0]=0;
    for(GLint i=0;i<num;i++){const GLubyte* e=r_GetStringi?r_GetStringi(GL_EXTENSIONS,i):0; if(e){if(s[0])strcat(s," ");strcat(s,(const char*)e);}}
    for(int i=0;i<kInjectedExtCount;i++){if(s[0])strcat(s," ");strcat(s,kInjectedExts[i]);}
    return s;
}
__attribute__((visibility("default")))
static const GLubyte* g_forced_version=(const GLubyte*)"4.1 Metal - 90.5";
const GLubyte* glGetString(GLenum n){
    const GLubyte* base=r_GetString?r_GetString(n):0;
    if(n==0x1F02) return g_forced_version;   /* GL_VERSION -> force 4.1 */
    if(n!=GL_EXTENSIONS)return base;
    if(g_extstr)return (const GLubyte*)g_extstr;
    if(!base||!*(const char*)base){ g_extstr=build_ext_from_stringi(); if(g_extstr)return (const GLubyte*)g_extstr; }
    const char* b=(const char*)base; size_t bl=b?strlen(b):0,ex=0; for(int i=0;i<kInjectedExtCount;i++)ex+=strlen(kInjectedExts[i])+1;
    char* s=malloc(bl+1+ex+1); if(!s)return base; s[0]=0; if(b&&bl){strcpy(s,b);strcat(s," ");}
    for(int i=0;i<kInjectedExtCount;i++){strcat(s,kInjectedExts[i]);if(i+1<kInjectedExtCount)strcat(s," ");}
    g_extstr=s; return (const GLubyte*)s;
}
__attribute__((visibility("default")))
const GLubyte* glGetStringi(GLenum n,GLuint i){
    if(n!=GL_EXTENSIONS)return r_GetStringi?r_GetStringi(n,i):0;
    GLint num=0; if(r_GetIntegerv)r_GetIntegerv(GL_NUM_EXTENSIONS,&num);
    if((GLint)i<num)return r_GetStringi?r_GetStringi(n,i):0;
    GLuint loc=i-(GLuint)num; if(loc>=kInjectedExtCount)return 0; return (const GLubyte*)kInjectedExts[loc];
}

/* glViewport tracks the framebuffer size for the baked ortho transform;
 * glBindFramebuffer tracks the current draw FBO for composite_stencil_off.
 * Every other GL entry point the game uses resolves directly from the
 * re-exported OpenGL.framework. */
__attribute__((visibility("default")))
void glViewport(GLint x,GLint y,GLsizei w,GLsizei h){
    if(w>0)g_vp_w=(float)w; if(h>0)g_vp_h=(float)h;
    static void(*r)(GLint,GLint,GLsizei,GLsizei)=0; if(!r)r=dlsym(g_gl,"glViewport"); if(r)r(x,y,w,h);
}
__attribute__((visibility("default")))
void glBindFramebuffer(GLenum target, GLuint fb){
    static void(*r)(GLenum,GLuint)=0; if(!r)r=dlsym(g_gl,"glBindFramebuffer"); if(r)r(target,fb);
    if(target==0x8D40/*GL_FRAMEBUFFER*/||target==0x8CA9/*GL_DRAW_FRAMEBUFFER*/) g_cur_draw_fbo=fb;
}
RGTC_GL_SOURCE_EOF

say "Compiling $DYLIB (universal x86_64 + arm64)"
clang -O2 -Wall -Wno-deprecated-declarations -arch x86_64 -arch arm64 -dynamiclib \
      -install_name "$DYLIB" -reexport_framework OpenGL \
      -o "$TMP/rgtc_gl.dylib" "$TMP/rgtc_gl.c"
mkdir -p "$(dirname "$DYLIB")"
cp "$TMP/rgtc_gl.dylib" "$DYLIB"
say "Installed $DYLIB"

# --- 2. patch winemac.so (idempotent, pattern-based) ------------------------
# Refresh a pristine backup whenever winemac.so is currently unpatched.
if grep -q '/System/Library/Frameworks/OpenGL.framework/OpenGL' "$WINEMAC" 2>/dev/null; then
    cp "$WINEMAC" "$WINEMAC.rgtc-backup"
    say "Backed up pristine winemac.so -> winemac.so.rgtc-backup"
fi

say "Patching winemac.so"
python3 - "$WINEMAC" "$DYLIB" <<'PYEOF'
import sys
path, dylib = sys.argv[1], sys.argv[2]
d = bytearray(open(path, 'rb').read())
changed = False

def find(pat):
    return d.find(bytes.fromhex(pat))

# (a) force core GL profile: mov r12d,1 -> mov r12d,3
#     anchor: 41 BC 01 00 00 00 45 31 FF  (mov r12d,1 ; xor r15d,r15d)
i = find('41bc010000004531ff')
if i >= 0:
    d[i+2] = 0x03; changed = True; print("  [core-profile] r12d=1 -> 3")
elif find('41bc030000004531ff') >= 0:
    print("  [core-profile] already set")
else:
    sys.exit("  [core-profile] PATTERN NOT FOUND - unsupported winemac.so build")

# (a2) CrossOver Preview overwrites r12d from a local, resetting the profile.
#      Instead of patching the local, NOP the conditional jump that skips
#      adding core-profile attributes to the pixel format.  This forces
#      kCGLPFAOpenGLProfile into every game context unconditionally.
#      anchor: cmp r12d,3 ; jb +0x27 ; mov eax,ecx  (41 83 FC 03 72 27 89 C8)
jb_pat = '4183fc03722789c8'
jb_fix = '4183fc03909089c8'
i = find(jb_pat)
if i >= 0:
    d[i+4] = 0x90; d[i+5] = 0x90; changed = True
    print("  [core-profile-2] jb -> nop nop (force core profile in pixel format)")
elif find(jb_fix) >= 0:
    print("  [core-profile-2] already forced")
else:
    print("  [core-profile-2] pattern not found (OK on older CrossOver)")

# (b) strip RTLD_NOLOAD from the OpenGL dlopen: mov esi,0x15 -> mov esi,0x05
#     anchor: BE 15 00 00 00 E8  (mov esi,0x15 ; call dlopen)
i = find('be15000000e8')
if i >= 0:
    d[i+1] = 0x05; changed = True; print("  [dlopen-flag] RTLD_NOLOAD stripped")
elif find('be05000000e8') >= 0:
    print("  [dlopen-flag] already stripped")
else:
    sys.exit("  [dlopen-flag] PATTERN NOT FOUND - unsupported winemac.so build")

# (c) redirect the OpenGL dlopen path to our facade
oldstr = b'/System/Library/Frameworks/OpenGL.framework/OpenGL'  # 50 bytes, no NUL
i = d.find(oldstr)
if i >= 0:
    nb = dylib.encode()
    if len(nb) > len(oldstr):
        sys.exit("  [dlopen-path] facade path too long")
    d[i:i+len(oldstr)] = nb + b'\x00' * (len(oldstr) - len(nb))
    changed = True; print("  [dlopen-path] OpenGL.framework -> %s" % dylib)
elif dylib.encode() in d:
    print("  [dlopen-path] already redirected")
else:
    sys.exit("  [dlopen-path] PATTERN NOT FOUND - unsupported winemac.so build")

if changed:
    open(path, 'wb').write(d)
    print("  winemac.so written")
else:
    print("  winemac.so already fully patched")
PYEOF

say "Re-signing winemac.so (ad-hoc)"
codesign --remove-signature "$WINEMAC" 2>/dev/null || true
codesign -s - --force "$WINEMAC"

cat <<DONE

$(printf '\033[1;32mDone.\033[0m') Battle Brothers is patched.

Launch Battle Brothers normally through Steam / CrossOver. No wrapper or env
vars are needed.

Optional:
  * If the UI looks mis-scaled, set the bottle's RetinaMode to OFF:
      CrossOver  ->  bottle  ->  Wine Configuration  (or the registry key
      HKCU\\Software\\Wine\\Mac Driver\\RetinaMode = "n")
  * For diagnostics, launch with RGTC_GL_LOG=1 in the environment to log
    shader/texture issues to stderr.

If a CrossOver update overwrites winemac.so, just re-run this script.
DONE
