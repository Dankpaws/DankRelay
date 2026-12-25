#define SHM_ONLY
#include "gpu.h"
#include "display.h"
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/glext.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>

static EGLDisplay d;
static EGLContext ctx;
static struct gbm_device *dev;
static int node;
static GLuint texture,fbo,staged;
static GLuint diff_program,bounds,snapshot,snapshot_fbo,staged_fbo,audit_readback;
static GLuint bounds_transfer,*mapped_bounds;
static int stage_w,stage_h,snapshot_current;
static int audit,flush_stage,diff_enabled=-1;
typedef void (*target_fn)(GLenum,void*);
static target_fn image_target;
const char *render_node_path(void) {
    static char path[128];
    const char *env=getenv("DR_RENDER_NODE");
    if(env && *env) return env;
    if(path[0]) return path;
    for(int n=128;n<144;n++) {
        char sys[128],vendor[32]={0};
        snprintf(sys,sizeof sys,"/sys/class/drm/renderD%d/device/vendor",n);
        FILE *f=fopen(sys,"r");
        if(!f) continue;
        if(fgets(vendor,sizeof vendor,f) && strstr(vendor,"0x10de")) {
            fclose(f);
            snprintf(path,sizeof path,"/dev/dri/renderD%d",n);
            return path;
        }
        fclose(f);
    }
    snprintf(path,sizeof path,"/dev/dri/renderD128");
    return path;
}
static void require(int ok,const char *what) {
    if(!ok) {
        fprintf(stderr,"%s failed EGL=%x GL=%x\n",what,eglGetError(),glGetError());
        exit(1);
    }
}
struct gbm_device *graphics_init(void) {
    audit=getenv("DR_FRAME_AUDIT")!=NULL;
    const char *flush=getenv("DR_STAGE_FLUSH");
    flush_stage=!audit && flush && !strcmp(flush,"1");
    const char *rpath=render_node_path();
    node=open(rpath,O_RDWR|O_CLOEXEC);
    if(node<0) { perror(rpath); exit(1); }
    dev=gbm_create_device(node);
    require(dev!=NULL,"gbm_create_device");
    d=eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR,dev,NULL);
    require(eglInitialize(d,NULL,NULL),"eglInitialize");
    require(eglBindAPI(EGL_OPENGL_API),"bind GL");
    ctx=eglCreateContext(d,EGL_NO_CONFIG_KHR,EGL_NO_CONTEXT,NULL);
    require(ctx!=EGL_NO_CONTEXT,"create GL context");
    require(eglMakeCurrent(d,EGL_NO_SURFACE,EGL_NO_SURFACE,ctx),"surfaceless");
    const char *renderer=(const char*)glGetString(GL_RENDERER);
    require(renderer && strstr(renderer,"NVIDIA"),"NVIDIA renderer");
    image_target=(target_fn)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    require(image_target!=NULL,"EGLImage texture extension");
    fprintf(stderr,"GL %s\n",renderer);
    return dev;
}
GLuint texture_from_fd(int fd,uint32_t stride,uint64_t modifier) {
    if(!import_window(fd,W,H,GBM_FORMAT_XRGB8888,0,stride,modifier)) exit(1);
    return texture;
}
static int usable(int ok,const char *what) {
    if(!ok) fprintf(stderr,"%s failed EGL=%x GL=%x\n",what,eglGetError(),glGetError());
    return ok;
}
static void discard_import(void) {
    glDeleteFramebuffers(1,&fbo);
    glDeleteTextures(1,&texture);
    fbo=texture=0;
}
int import_window(int fd,int width,int height,uint32_t format,uint32_t offset,
                   uint32_t stride,uint64_t modifier) {
    snapshot_current=0;
    static int last_w,last_h;
    static uint32_t last_format;
    static uint64_t last_modifier;
    EGLAttrib attrs[]={
        EGL_WIDTH,width,EGL_HEIGHT,height,EGL_LINUX_DRM_FOURCC_EXT,format,
        EGL_DMA_BUF_PLANE0_FD_EXT,fd,EGL_DMA_BUF_PLANE0_OFFSET_EXT,offset,
        EGL_DMA_BUF_PLANE0_PITCH_EXT,stride,
        EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT,(uint32_t)modifier,
        EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT,modifier>>32,EGL_NONE};
    EGLImage image=eglCreateImage(d,EGL_NO_CONTEXT,EGL_LINUX_DMA_BUF_EXT,NULL,attrs);
    close(fd);
    if(!usable(image!=EGL_NO_IMAGE,"DMA-BUF import")) goto failed;
    if(!texture) {
        glGenTextures(1,&texture);
        glBindTexture(GL_TEXTURE_2D,texture);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
    } else glBindTexture(GL_TEXTURE_2D,texture);
    image_target(GL_TEXTURE_2D,image);
    eglDestroyImage(d,image);
    if(!usable(glGetError()==GL_NO_ERROR,"EGLImage texture")) goto failed;
    // The attachment follows level zero when the EGLImage replaces its storage.
    int validate=!fbo || width!=last_w || height!=last_h ||
                 format!=last_format || modifier!=last_modifier;
    if(!fbo) {
        glGenFramebuffers(1,&fbo);
        glBindFramebuffer(GL_FRAMEBUFFER,fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,texture,0);
    } else glBindFramebuffer(GL_FRAMEBUFFER,fbo);
    if(validate) {
        if(!usable(glCheckFramebufferStatus(GL_FRAMEBUFFER)==GL_FRAMEBUFFER_COMPLETE,"DMA-BUF FBO"))
            goto failed;
        last_w=width; last_h=height;
        last_format=format; last_modifier=modifier;
    }
    return 1;
failed:
    discard_import();
    return 0;
}
// NVENC can reject external EGLImage textures. Keep the copy on the GPU.
GLuint stage_texture(void) {
    return stage_window(W,H);
}
// Diagnostic only. Compare the NVENC input with the still-locked producer
// buffer. A producer writing after the GPU copy must not be sampled yet.
static void audit_frame(void) {
    static unsigned char early[32*W*4],late[32*W*4];
    if(!audit_readback) {
        glGenFramebuffers(1,&audit_readback);
        glBindFramebuffer(GL_READ_FRAMEBUFFER,audit_readback);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,staged,0);
    } else glBindFramebuffer(GL_READ_FRAMEBUFFER,audit_readback);
    glReadPixels(0,H-32,W,32,GL_BGRA,GL_UNSIGNED_BYTE,early);
    glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
    usleep(2000);
    glReadPixels(0,H-32,W,32,GL_BGRA,GL_UNSIGNED_BYTE,late);
    int dark[2]={0},edges[2]={0},changed=0;
    for(int j=0;j<2;j++) {
        unsigned char *a=j?late:early;
        int prev=0;
        for(int i=0;i<32*W;i++) {
            int v=(16*a[4*i]+157*a[4*i+1]+47*a[4*i+2])>>8;
            dark[j]+=v<56;
            edges[j]+=i%W && abs(v-prev)>38;
            prev=v;
            if(j) changed+=abs((int)early[4*i+1]-a[4*i+1])>40;
        }
    }
    fprintf(stderr,"audit %d %d %d %d %d\n",changed,
        edges[0],dark[0]*100/(32*W),edges[1],dark[1]*100/(32*W));
}
void display_resize(int width,int height) {
    snapshot_current=0;
    (void)width; (void)height;
    glDeleteFramebuffers(1,&audit_readback);
    glDeleteFramebuffers(1,&staged_fbo);
    glDeleteFramebuffers(1,&snapshot_fbo);
    glDeleteTextures(1,&snapshot);
    glDeleteTextures(1,&staged);
    audit_readback=staged_fbo=snapshot_fbo=snapshot=staged=0;
    stage_w=stage_h=0;
}
GLuint stage_window(int width,int height) {
    if(!staged || stage_w!=CUR_W || stage_h!=CUR_H) {
        display_resize(CUR_W,CUR_H);
        glGenTextures(1,&staged);
        glBindTexture(GL_TEXTURE_2D,staged);
        glTexStorage2D(GL_TEXTURE_2D,1,GL_RGBA8,CUR_W,CUR_H);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
        stage_w=CUR_W; stage_h=CUR_H;
    }
    // Keep the texture registered with NVENC and avoid rereading the producer.
    int reuse=snapshot_current && width==CUR_W && height==CUR_H;
    snapshot_current=0;
    if(reuse) {
        glCopyImageSubData(snapshot,GL_TEXTURE_2D,0,0,0,0,staged,GL_TEXTURE_2D,0,0,0,0,width,height,1);
    } else {
        glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
        glBindTexture(GL_TEXTURE_2D,staged);
        if(width!=CUR_W || height!=CUR_H) glClearTexImage(staged,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
        glCopyTexSubImage2D(GL_TEXTURE_2D,0,0,0,0,0,width,height);
    }
    // Flush submits the copy but relies on NVENC's GL interop to order the
    // subsequent map. Keep completion explicit unless opted in on a tested driver.
    if(flush_stage) glFlush();
    else glFinish();
    if(audit && width==W && height==H && CUR_W==W && CUR_H==H) audit_frame();
    int error=glGetError();
    if(error) {
        fprintf(stderr,"stage: %x\n",error);
        return 0;
    }
    return staged;
}
int read_staged(void) {
    if(!staged) return 0;
    if(!staged_fbo) {
        glGenFramebuffers(1,&staged_fbo);
        glBindFramebuffer(GL_READ_FRAMEBUFFER,staged_fbo);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,staged,0);
        if(glCheckFramebufferStatus(GL_READ_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE) {
            glDeleteFramebuffers(1,&staged_fbo);
            staged_fbo=0;
            return 0;
        }
    } else glBindFramebuffer(GL_READ_FRAMEBUFFER,staged_fbo);
    return usable(glGetError()==GL_NO_ERROR,"staged read");
}
int stage_tile(int x,int y,int w,int h) {
    snapshot_current=0;
    if(!staged) return 0;
    glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
    glBindTexture(GL_TEXTURE_2D,staged);
    glCopyTexSubImage2D(GL_TEXTURE_2D,0,x,y,x,y,w,h);
    return read_staged();
}

static int has_buffer_storage(void) {
    GLint major,minor,n;
    glGetIntegerv(GL_MAJOR_VERSION,&major);
    glGetIntegerv(GL_MINOR_VERSION,&minor);
    if(major>4 || (major==4 && minor>=4)) return 1;
    glGetIntegerv(GL_NUM_EXTENSIONS,&n);
    for(int i=0;i<n;i++)
        if(!strcmp((const char *)glGetStringi(GL_EXTENSIONS,i),"GL_ARB_buffer_storage")) return 1;
    return 0;
}

// On sparse commits KWin can report full output damage. Compare the exact
// snapshot we will read against the previous staged (pre-encode) image.
// One changed flag per 16x16 block; the bounds readback is four integers.
static int init_diff(void) {
    // Probe two rows first. Issue the remaining fetches together so unchanged
    // blocks don't pay for a dependent branch after every texture lookup.
    const char *source=
        "#version 430\n"
        "#if defined(GL_KHR_shader_subgroup_vote) && defined(GL_KHR_shader_subgroup_basic)\n"
        "#extension GL_KHR_shader_subgroup_basic : enable\n"
        "#extension GL_KHR_shader_subgroup_vote : enable\n"
        "#define VOTE 1\n"
        "#else\n"
        "shared uint flags[32];\n"
        "#endif\n"
        "layout(local_size_x=16,local_size_y=2) in;\n"
        "layout(binding=0) uniform sampler2D a;\n"
        "layout(binding=1) uniform sampler2D b;\n"
        "layout(std430,binding=0) buffer Bounds { uint l,t,r,d; };\n"
        "bool differs(ivec2 p){ return any(notEqual(texelFetch(a,p,0).rgb,texelFetch(b,p,0).rgb)); }\n"
        "void main(){\n"
        " uvec2 q=gl_WorkGroupID.xy*16u;\n"
        " ivec2 p=ivec2(q+gl_LocalInvocationID.xy);\n"
        " bool dirty=differs(p);\n"
        "#ifdef VOTE\n"
        " dirty=subgroupAny(dirty);\n"
        "#endif\n"
        " if(!dirty){\n"
        "  uint changed=0u;\n"
        "  for(int i=1;i<8;i++) changed|=uint(differs(p+ivec2(0,2*i)));\n"
        "  dirty=changed!=0u;\n"
        " }\n"
        "#ifdef VOTE\n"
        " dirty=subgroupAny(dirty);\n"
        " if(!subgroupElect()) return;\n"
        "#else\n"
        " flags[gl_LocalInvocationIndex]=uint(dirty); barrier();\n"
        " if(gl_LocalInvocationIndex!=0u) return;\n"
        " for(int i=1;i<32 && !dirty;i++) dirty=flags[i]!=0u;\n"
        "#endif\n"
        " if(dirty){\n"
        "  atomicMin(l,q.x); atomicMin(t,q.y); atomicMax(r,q.x+16u); atomicMax(d,q.y+16u);\n"
        " }}\n";
    diff_program=glCreateShaderProgramv(GL_COMPUTE_SHADER,1,&source);
    GLint ok=0;
    glGetProgramiv(diff_program,GL_LINK_STATUS,&ok);
    if(!ok) return 0;
    glGenBuffers(1,&bounds);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,bounds);
    GLsizeiptr size=4*sizeof(GLuint);
    int storage=has_buffer_storage();
    if(storage) glBufferStorage(GL_SHADER_STORAGE_BUFFER,size,NULL,GL_DYNAMIC_STORAGE_BIT);
    else glBufferData(GL_SHADER_STORAGE_BUFFER,size,NULL,GL_DYNAMIC_COPY);
    if(glGetError()!=GL_NO_ERROR) return 0;
    // Keep contended shader atomics in GPU memory, off the coherent mapping.
    if(storage) {
        GLbitfield flags=GL_MAP_READ_BIT|GL_MAP_WRITE_BIT|GL_MAP_PERSISTENT_BIT|GL_MAP_COHERENT_BIT;
        glGenBuffers(1,&bounds_transfer);
        glBindBuffer(GL_COPY_WRITE_BUFFER,bounds_transfer);
        glBufferStorage(GL_COPY_WRITE_BUFFER,size,NULL,flags);
        mapped_bounds=glMapBufferRange(GL_COPY_WRITE_BUFFER,0,size,flags);
        if(!mapped_bounds) {
            glGetError();
            glDeleteBuffers(1,&bounds_transfer);
            bounds_transfer=0;
        }
    }
    return glGetError()==GL_NO_ERROR;
}

static int ensure_snapshot(void) {
    if(snapshot) return 1;
    glGenTextures(1,&snapshot);
    glBindTexture(GL_TEXTURE_2D,snapshot);
    glTexStorage2D(GL_TEXTURE_2D,1,GL_RGBA8,CUR_W,CUR_H);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
    glGenFramebuffers(1,&snapshot_fbo);
    glBindFramebuffer(GL_READ_FRAMEBUFFER,snapshot_fbo);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,snapshot,0);
    int ok=glCheckFramebufferStatus(GL_READ_FRAMEBUFFER)==GL_FRAMEBUFFER_COMPLETE;
    if(glGetError()==GL_NO_ERROR && ok) return 1;
    glDeleteFramebuffers(1,&snapshot_fbo);
    glDeleteTextures(1,&snapshot);
    snapshot_fbo=snapshot=0;
    glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
    return 0;
}

int sparse_damage(int *x,int *y,int *w,int *h) {
    snapshot_current=0;
    if((CUR_W&15) || (CUR_H&15)) return 0;
    if(diff_enabled<0) diff_enabled=init_diff();
    if(!diff_enabled || !ensure_snapshot()) return 0;
    GLuint box[]={(GLuint)CUR_W,(GLuint)CUR_H,0,0};
    glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
    glBindTexture(GL_TEXTURE_2D,snapshot);
    glCopyTexSubImage2D(GL_TEXTURE_2D,0,0,0,0,0,CUR_W,CUR_H);
    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D,staged);
    glActiveTexture(GL_TEXTURE0);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,bounds);
    if(mapped_bounds) {
        memcpy(mapped_bounds,box,sizeof box);
        glBindBuffer(GL_COPY_WRITE_BUFFER,bounds_transfer);
        glCopyBufferSubData(GL_COPY_WRITE_BUFFER,GL_SHADER_STORAGE_BUFFER,0,0,sizeof box);
    } else glBufferSubData(GL_SHADER_STORAGE_BUFFER,0,sizeof box,box);
    glUseProgram(diff_program);
    glDispatchCompute(CUR_W/16,CUR_H/16,1);
    glUseProgram(0);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    if(mapped_bounds) {
        glCopyBufferSubData(GL_SHADER_STORAGE_BUFFER,GL_COPY_WRITE_BUFFER,0,0,sizeof box);
        glMemoryBarrier(GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT);
        GLsync fence=glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE,0);
        GLenum result=GL_WAIT_FAILED;
        if(fence) {
            result=glClientWaitSync(fence,GL_SYNC_FLUSH_COMMANDS_BIT,GL_TIMEOUT_IGNORED);
            glDeleteSync(fence);
        }
        if(result==GL_ALREADY_SIGNALED || result==GL_CONDITION_SATISFIED)
            memcpy(box,mapped_bounds,sizeof box);
        else diff_enabled=0;
    } else {
        glGetBufferSubData(GL_SHADER_STORAGE_BUFFER,0,sizeof box,box);
    }
    if(glGetError()!=GL_NO_ERROR || !diff_enabled) { diff_enabled=0; return 0; }
    if(!box[2]) { *w=*h=0; return 1; }
    if(box[2]>(GLuint)CUR_W || box[3]>(GLuint)CUR_H || box[0]>=box[2] || box[1]>=box[3]) return 0;
    if((box[2]-box[0])*(box[3]-box[1])>65536) {
        snapshot_current=1;
        return 0;
    }
    *x=box[0]; *y=box[1]; *w=box[2]-box[0]; *h=box[3]-box[1];
    glBindFramebuffer(GL_READ_FRAMEBUFFER,snapshot_fbo);
    glBindTexture(GL_TEXTURE_2D,staged);
    glCopyTexSubImage2D(GL_TEXTURE_2D,0,*x,*y,*x,*y,*w,*h);
    return 1;
}

void graphics_finish(void) {
    if(diff_program) glDeleteProgram(diff_program);
    if(mapped_bounds) {
        glBindBuffer(GL_COPY_WRITE_BUFFER,bounds_transfer);
        glUnmapBuffer(GL_COPY_WRITE_BUFFER);
        mapped_bounds=NULL;
    }
    glDeleteBuffers(1,&bounds_transfer);
    glDeleteBuffers(1,&bounds);
    diff_program=bounds=bounds_transfer=0;
    diff_enabled=-1;
    display_resize(0,0);
    discard_import();
    eglMakeCurrent(d,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
    eglDestroyContext(d,ctx);
    eglTerminate(d);
    gbm_device_destroy(dev);
    close(node);
}
