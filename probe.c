// Single-surface compositor for a private socketpair, never a public Wayland socket.
#include <wayland-server.h>
#include <cuda.h>
#include <ffnvcodec/nvEncodeAPI.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <time.h>

#include "gpu.h"
#include "display.h"
static int dma;
static GLuint input_texture;
static CUevent ready;
static struct wl_resource *gpu_buffer;
static NV_ENCODE_API_FUNCTION_LIST api;
static void *enc,*resource,*bitstream,*mapped;
static CUdeviceptr pixels;
static size_t pitch;
static struct wl_display *display;
static struct wl_resource *pending;
static int x,y,w,h,sequence;
static CUcontext encoder_ctx;
static NV_ENC_CONFIG config;
static NV_ENC_INITIALIZE_PARAMS init;
static uint32_t preset_vbv,preset_delay;
static unsigned bitrate=60000000;
static int use_av1;
#ifdef APP_TEST
#include <zlib.h>
int out_w=W, out_h=H;
static int reference;  // The staged image matches what the viewer was sent.
#endif
#define TRY(call) do { int rc=(call); if(rc){fprintf(stderr,"%s: %d\n",#call,rc);return 0;} }while(0)
static void rate_params(void) {
    NV_ENC_RC_PARAMS *rc=&config.rcParams;
    rc->averageBitRate=bitrate;
    // Keep the preset's buffering time constant as the rate changes.
    rc->vbvBufferSize=(uint64_t)preset_vbv*bitrate/60000000;
    rc->vbvInitialDelay=(uint64_t)preset_delay*bitrate/60000000;
}
// Tear down whatever exists; a failed encoder may reject any of these calls.
static void close_encoder(void) {
    if(enc) {
        if(mapped) api.nvEncUnmapInputResource(enc,mapped);
        if(resource) api.nvEncUnregisterResource(enc,resource);
        if(bitstream) api.nvEncDestroyBitstreamBuffer(enc,bitstream);
        api.nvEncDestroyEncoder(enc);
    }
    enc=resource=bitstream=mapped=NULL;
}
static int open_encoder_once(void) {
    api.version=NV_ENCODE_API_FUNCTION_LIST_VER;
    TRY(NvEncodeAPICreateInstance(&api));
    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS session={
        .version=NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER,.deviceType=NV_ENC_DEVICE_TYPE_CUDA,
        .device=encoder_ctx,.apiVersion=NVENCAPI_VERSION};
    if(dma) session.deviceType=NV_ENC_DEVICE_TYPE_OPENGL;
    TRY(api.nvEncOpenEncodeSessionEx(&session,&enc));
    NV_ENC_PRESET_CONFIG preset={.version=NV_ENC_PRESET_CONFIG_VER,
                                .presetCfg.version=NV_ENC_CONFIG_VER};
    GUID codec=dma && use_av1 ? NV_ENC_CODEC_AV1_GUID : NV_ENC_CODEC_HEVC_GUID;
    TRY(api.nvEncGetEncodePresetConfigEx(enc,codec,NV_ENC_PRESET_P1_GUID,
                                          NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,&preset));
    config=preset.presetCfg;
    NV_ENC_CONFIG *cfg=&config;
    cfg->frameIntervalP=1;
    cfg->rcParams.enableLookahead=0;
    cfg->rcParams.rateControlMode=NV_ENC_PARAMS_RC_CBR;
    preset_vbv=cfg->rcParams.vbvBufferSize;
    preset_delay=cfg->rcParams.vbvInitialDelay;
    rate_params();
    if(dma && use_av1) {
        NV_ENC_CONFIG_AV1 *v=&cfg->encodeCodecConfig.av1Config;
        v->inputBitDepth=NV_ENC_BIT_DEPTH_8;
        v->outputBitDepth=getenv("DR_AV1_8BIT") ? NV_ENC_BIT_DEPTH_8 : NV_ENC_BIT_DEPTH_10;
        v->colorRange=0;
        v->colorPrimaries=NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        v->transferCharacteristics=NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709;
        v->matrixCoefficients=NV_ENC_VUI_MATRIX_COEFFS_BT709;
    } else if(dma) {
        NV_ENC_CONFIG_HEVC_VUI_PARAMETERS *v=&cfg->encodeCodecConfig.hevcConfig.hevcVUIParameters;
        v->videoSignalTypePresentFlag=1;
        v->videoFormat=5;
        v->videoFullRangeFlag=0;
        v->colourDescriptionPresentFlag=1;
        v->colourPrimaries=NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        v->transferCharacteristics=NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709;
        v->colourMatrix=NV_ENC_VUI_MATRIX_COEFFS_BT709;
    }
    init=(NV_ENC_INITIALIZE_PARAMS){
        .version=NV_ENC_INITIALIZE_PARAMS_VER,.encodeGUID=codec,
        .presetGUID=NV_ENC_PRESET_P1_GUID,.encodeWidth=CUR_W,.encodeHeight=CUR_H,
        .darWidth=CUR_W,.darHeight=CUR_H,.frameRateNum=60,.frameRateDen=1,
        .enablePTD=1,.encodeConfig=cfg,.tuningInfo=NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY};
    TRY(api.nvEncInitializeEncoder(enc,&init));
    NV_ENC_CREATE_BITSTREAM_BUFFER out={.version=NV_ENC_CREATE_BITSTREAM_BUFFER_VER};
    TRY(api.nvEncCreateBitstreamBuffer(enc,&out));
    bitstream=out.bitstreamBuffer;
    return 1;
}
static int open_encoder(void) {
    if(open_encoder_once()) return 1;
    close_encoder();
    if(dma && use_av1) {
        fprintf(stderr,"AV1 init failed; falling back to HEVC\n");
        use_av1=0;
        if(open_encoder_once()) return 1;
        close_encoder();
    }
    return 0;
}
static void setup(CUcontext ctx,int gpu) {
    encoder_ctx=ctx;
    const char *c=getenv("DR_CODEC");
    use_av1=c && !strcmp(c,"av1");
    if(!open_encoder()) exit(1);
    if(!gpu && !dma) CHECK(cuMemAllocPitch(&pixels,&pitch,W*4,H,16));
}
static int register_pixels(void) {
    NV_ENC_REGISTER_RESOURCE reg={
        .version=NV_ENC_REGISTER_RESOURCE_VER,.resourceType=NV_ENC_INPUT_RESOURCE_TYPE_CUDADEVICEPTR,
        .width=CUR_W,.height=CUR_H,.pitch=pitch,.resourceToRegister=(void*)pixels,
        .bufferFormat=NV_ENC_BUFFER_FORMAT_ARGB};
    NV_ENC_INPUT_RESOURCE_OPENGL_TEX gl={0};
    if(dma) {
        gl.texture=input_texture;
        gl.target=GL_TEXTURE_2D;
        reg.resourceType=NV_ENC_INPUT_RESOURCE_TYPE_OPENGL_TEX;
        reg.resourceToRegister=&gl;
        reg.bufferFormat=NV_ENC_BUFFER_FORMAT_ABGR;
        reg.pitch=pitch=CUR_W*4;
    }
    TRY(api.nvEncRegisterResource(enc,&reg));
    resource=reg.registeredResource;
    return 1;
}
static void import_buffer(struct wl_client *c,struct wl_resource *r,uint32_t id,
                          struct wl_array *a,struct wl_array *b) {
    CUipcMemHandle mem;
    CUipcEventHandle event;
    if(pixels || a->size!=sizeof mem || b->size!=sizeof event) exit(1);
    memcpy(&mem,a->data,sizeof mem);
    memcpy(&event,b->data,sizeof event);
    CHECK(cuIpcOpenMemHandle(&pixels,mem,CU_IPC_MEM_LAZY_ENABLE_PEER_ACCESS));
    CHECK(cuIpcOpenEventHandle(&ready,event));
    pitch=STRIDE;
    if(!register_pixels()) exit(1);
    gpu_buffer=wl_resource_create(c,&wl_buffer_interface,1,id);
    if(!gpu_buffer) exit(1);
}
static void bind_gpu(struct wl_client *c,void *data,uint32_t version,uint32_t id) {
    static const struct { __typeof__(import_buffer) *create_buffer; } impl={import_buffer};
    wl_resource_set_implementation(wl_resource_create(c,&gpu_interface,1,id),&impl,NULL,NULL);
}
// Only one tile is live at a time. fwrite consumes it before the next read.
static unsigned char *scratch;
static unsigned char *tile_buffer(size_t size) {
    static size_t capacity;
    if(size>capacity) {
        size_t next=capacity ? capacity : 4096;
        while(next<size) next*=2;
        scratch=realloc(scratch,next);
        if(!scratch) exit(1);
        capacity=next;
    }
    return scratch;
}
static void init_output(void) {
    // Supply storage explicitly: libc may ignore the size with a NULL buffer.
    static char buffer[256*1024];
    if(setvbuf(stdout,buffer,_IOFBF,sizeof buffer)) exit(1);
}
// Local replay records: sequence, kind, rectangle, payload size, then bytes.
static void record(char kind,const void *bytes,size_t size) {
    printf("%d %c %d %d %d %d %zu\n",sequence,kind,x,y,w,h,size);
    if(size && fwrite(bytes,1,size,stdout)!=size) exit(1);
}
static int video(void) {
    double start=now();
    NV_ENC_MAP_INPUT_RESOURCE map={.version=NV_ENC_MAP_INPUT_RESOURCE_VER,.registeredResource=resource};
    TRY(api.nvEncMapInputResource(enc,&map));
    mapped=map.mappedResource;
    NV_ENC_PIC_PARAMS pic={
        .version=NV_ENC_PIC_PARAMS_VER,.inputWidth=CUR_W,.inputHeight=CUR_H,.inputPitch=pitch,
        .inputBuffer=map.mappedResource,.bufferFmt=map.mappedBufferFmt,.outputBitstream=bitstream,
        .pictureStruct=NV_ENC_PIC_STRUCT_FRAME,.inputTimeStamp=sequence};
    if(!sequence) pic.encodePicFlags=NV_ENC_PIC_FLAG_FORCEIDR|NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
    TRY(api.nvEncEncodePicture(enc,&pic));
    NV_ENC_LOCK_BITSTREAM lock={.version=NV_ENC_LOCK_BITSTREAM_VER,.outputBitstream=bitstream};
    TRY(api.nvEncLockBitstream(enc,&lock));
    fprintf(stderr,"encode_ms %.3f\n",now()-start);
    record(dma && use_av1 ? 'A' : 'V',lock.bitstreamBufferPtr,lock.bitstreamSizeInBytes);
    TRY(api.nvEncUnlockBitstream(enc,bitstream));
    TRY(api.nvEncUnmapInputResource(enc,map.mappedResource));
    mapped=NULL;
    return 1;
}
static void attach(struct wl_client *c,struct wl_resource *s,struct wl_resource *b,int32_t dx,int32_t dy) {
    if(dx || dy || pending || !b) exit(1);
    pending=b;
}
static void damage(struct wl_client *c,struct wl_resource *s,int32_t a,int32_t b,int32_t width,int32_t height) {
    if(w || a<0 || b<0 || width<=0 || height<=0 || width>W-a || height>H-b) exit(1);
    x=a;y=b;w=width;h=height;
}
static void commit(struct wl_client *c,struct wl_resource *s) {
    if(!w && !pending) record('I',NULL,0);
    else {
        if(!pending || !w || (!sequence && w*h!=W*H)) exit(1);
        struct wl_shm_buffer *b=NULL;
        unsigned char *src=NULL;
        double start=now();
        if(dma) {
            dma_texture(pending);
            if(w*h>W*H/16) {
                input_texture=stage_texture();
                fprintf(stderr,"stage_ms %.4f\n",now()-start);
                if(!resource && !register_pixels()) exit(1);
            }
        } else if(pending==gpu_buffer) {
            CHECK(cuEventSynchronize(ready));
            fprintf(stderr,"wait_ms %.4f\n",now()-start);
        } else {
            b=wl_shm_buffer_get(pending);
            if(!b || wl_shm_buffer_get_width(b)!=W || wl_shm_buffer_get_height(b)!=H ||
               wl_shm_buffer_get_stride(b)!=W*4 || wl_shm_buffer_get_format(b)!=WL_SHM_FORMAT_XRGB8888) exit(1);
            wl_shm_buffer_begin_access(b);
            src=wl_shm_buffer_get_data(b);
            CUDA_MEMCPY2D copy={.srcMemoryType=CU_MEMORYTYPE_HOST,.srcHost=src,
                .srcPitch=W*4,.srcXInBytes=x*4,.srcY=y,.dstMemoryType=CU_MEMORYTYPE_DEVICE,
                .dstDevice=pixels,.dstPitch=pitch,.dstXInBytes=x*4,.dstY=y,.WidthInBytes=w*4,.Height=h};
            CHECK(cuMemcpy2D(&copy));
            fprintf(stderr,"upload_ms %.4f\n",now()-start);
        }
        if(w*h<=W*H/16) {
            unsigned char *tile=tile_buffer((size_t)w*h*4);
            if(dma) {
                glReadPixels(x,y,w,h,GL_BGRA,GL_UNSIGNED_BYTE,tile);
                CHECK(glGetError());
                fprintf(stderr,"tile_readback_bytes %d\n",w*h*4);
            } else if(src) {
                for(int i=0;i<h;i++) memcpy(tile+i*w*4,src+((y+i)*W+x)*4,w*4);
            } else {
                CUDA_MEMCPY2D patch={.srcMemoryType=CU_MEMORYTYPE_DEVICE,.srcDevice=pixels,
                    .srcPitch=pitch,.srcXInBytes=x*4,.srcY=y,.dstMemoryType=CU_MEMORYTYPE_HOST,
                    .dstHost=tile,.dstPitch=w*4,.WidthInBytes=w*4,.Height=h};
                CHECK(cuMemcpy2D(&patch));
                fprintf(stderr,"tile_readback_bytes %d\n",w*h*4);
            }
            record('T',tile,w*h*4);
        } else {
            x=y=0;w=W;h=H;
            if(!video()) exit(1);
        }
        if(b) wl_shm_buffer_end_access(b);
        wl_buffer_send_release(pending);
    }
    pending=NULL;x=y=w=h=0;sequence++;
}
static const struct wl_surface_interface surface={.attach=attach,.damage=damage,.commit=commit};
static void create(struct wl_client *c,struct wl_resource *r,uint32_t id) {
    wl_resource_set_implementation(wl_resource_create(c,&wl_surface_interface,1,id),&surface,NULL,NULL);
}
static const struct wl_compositor_interface compositor={.create_surface=create};
static void bind_comp(struct wl_client *c,void *data,uint32_t version,uint32_t id) {
    wl_resource_set_implementation(wl_resource_create(c,&wl_compositor_interface,1,id),&compositor,NULL,NULL);
}
static void done(struct wl_listener *l,void *data) {wl_display_terminate(display);}
extern int scene(int,int);
extern int gpu_scene(int,int,int);
#ifdef APP_TEST
static z_stream zs;
static int tile_zlib;
static unsigned char *compressed;
static size_t capacity;

static void init_tile_zlib(void) {
    const char *setting=getenv("DR_TILE_ZLIB");
    tile_zlib=(!setting || strcmp(setting,"0")) && deflateInit(&zs,1)==Z_OK;
}
static void finish_tile_zlib(void) {
    if(tile_zlib) deflateEnd(&zs);
    free(compressed);
    compressed=NULL;
    capacity=0;
    tile_zlib=0;
}
static void record_tile(const void *bytes,size_t size) {
    if(tile_zlib && size>=4096 && deflateReset(&zs)==Z_OK) {
        // Each tile is an independent stream. Output as large as the input
        // is discarded, so we never need more than the raw tile size.
        if(size>capacity) {
            unsigned char *buf=realloc(compressed,size);
            if(!buf) goto raw;
            compressed=buf;
            capacity=size;
        }
        zs.next_in=(Bytef *)bytes;
        zs.avail_in=size;
        zs.next_out=compressed;
        zs.avail_out=size;
        if(deflate(&zs,Z_FINISH)==Z_STREAM_END && zs.total_out<size) {
            record('Z',compressed,zs.total_out);
            return;
        }
    }
raw:
    record('T',bytes,size);
}

extern int run_app(struct wl_display *);
extern int input_locked(void);
void reset_stream(void) {
    sequence=0;
    puts("reset");
    fflush(stdout);
}
void set_bitrate(unsigned bps) {
    if(bps<2000000 || bps>100000000 || bps==bitrate) return;
    unsigned old=bitrate;
    bitrate=bps;
    rate_params();
    if(!enc) return;  // open_encoder() applies it.
    NV_ENC_RECONFIGURE_PARAMS change={.version=NV_ENC_RECONFIGURE_PARAMS_VER,.reInitEncodeParams=init};
    int rc=api.nvEncReconfigureEncoder(enc,&change);
    if(rc) {
        fprintf(stderr,"nvEncReconfigureEncoder: %d\n",rc);
        bitrate=old;
        rate_params();
    }
}
int set_codec(int av1) {
    av1=av1 ? 1 : 0;
    if(av1==use_av1) return 0;
    use_av1=av1;
    close_encoder();
    return 1;
}
static int clamp_dim(int v,int lo,int hi) {
    if(v<lo) v=lo;
    if(v>hi) v=hi;
    return v & ~15;
}
int set_resolution(int nw,int nh) {
    nw=clamp_dim(nw,640,7680);
    nh=clamp_dim(nh,480,4320);
    if(nw==out_w && nh==out_h) return 0;
    out_w=nw; out_h=nh;
    close_encoder();
    display_resize(out_w,out_h);
    reference=0;
    return 1;
}
// The staged image always matches what the viewer was last sent, except that
// video is lossy. `lossy` marks the grid cells still showing video pixels.
enum { COLS=4, ROWS=8, SETTLE_WAIT=150, SETTLE_TICK=25 };
static uint32_t lossy;
static int lossy_row;          // rows already sent in the first lossy cell
static int restart;            // a video frame or failure since settle_arm()
// The viewer draws once per record, so at 60 small updates a second there is
// no room for extra ones. A cleanup piece then takes one update's place, and
// that update, already staged, goes out merged with the next one.
static int owed_x,owed_y,owed_w,owed_h,want;
static double updated,rest;    // last update; earliest time for another piece
static int busy;
static double level,level_at,density,measured;

// Roughly what the bridge's zlib level 1 will make of these pixels: runs and
// repeats of the row above are cheap, new colors are not. Errs high. Stops
// at the first 16-row boundary reaching the limit. Keep the uncapped
// estimate across strips, including vertical comparisons across their seams.
static size_t scan_rows(const uint32_t *p,int width,int end,size_t limit,int *rows) {
    size_t cost=0;
    int j=*rows;
    for(;j<end;) {
        const uint32_t *row=p+(size_t)j*width;
        unsigned fresh=1,edges=1;
        if(!j) {
            for(int i=1;i<width;i++) edges+=row[i]!=row[i-1];
            fresh=edges;
        } else {
            const uint32_t *up=row-width;
            for(int i=1;i<width;i++) {
                unsigned edge=row[i]!=row[i-1];
                edges+=edge;
                fresh+=edge & (row[i]!=up[i]);
            }
        }
        cost+=fresh*4+edges+width/50;
        j++;
        if(cost>=limit && !(j&15)) break;
    }
    *rows=j;
    return cost;
}
static size_t tile_cost(const uint32_t *p,int width,int height,size_t limit,int *rows) {
    int j=0;
    size_t cost=scan_rows(p,width,height,limit,&j);
    size_t raw=(size_t)width*j*4;
    if(rows) *rows=j;
    return cost<raw ? cost : raw;
}
// Small regions that keep changing (a video in a window) can need more than
// the link has. Drain half the bitrate; past 200 ms worth of link time, use
// video until about half a second of quiet.
static int spend(size_t cost,double current) {
    double limit=bitrate/8.0*0.2;
    level-=(current-level_at)*bitrate/16000.0;
    if(level<0) level=0;
    level_at=current;
    level+=cost;
    if(level>limit*1.5) level=limit*1.5;
    if(!busy) busy=level>limit;
    else busy=level>=limit/4;
    return busy;
}
static int read_rows(unsigned char *tile,int first,int count) {
    glReadPixels(x,y+first,w,count,GL_BGRA,GL_UNSIGNED_BYTE,tile+(size_t)first*w*4);
    int error=glGetError();
    if(!error) return 1;
    fprintf(stderr,"tile readback: %x\n",error);
    return 0;
}
static unsigned char *read_tile(void) {
    unsigned char *tile=tile_buffer((size_t)w*h*4);
    return read_rows(tile,0,h) ? tile : NULL;
}
static int send_staged(int left,int top,int width,int height) {
    x=left;y=top;w=width;h=height;
    unsigned char *tile=read_staged() ? read_tile() : NULL;
    if(!tile) return 0;
    record_tile(tile,(size_t)w*h*4);
    sequence++;
    if(fflush(stdout)) exit(1);
    return 1;
}
static int settle_piece(void);
// Zero means the caller must start over with a full frame.
int app_frame(int width,int height,int left,int top,int right,int bottom) {
    static int last_w,last_h;
    static double previous;
    double current=now(),gap=current-previous;
    previous=current;
    int resized=!sequence || !reference || width!=last_w || height!=last_h;
    last_w=width;
    last_h=height;
    x=left;y=top;w=right-left;h=bottom-top;
    if(!resized && (!w || !h)) return 1;
    // Avoid an extra GPU pass during continuous motion. A GPU-detected tile
    // is already in the staged image, copied from the same snapshot.
    int sparse=!resized && gap>=45 && w*h>CUR_W*CUR_H/16 &&
        width==CUR_W && height==CUR_H && getenv("DR_SPARSE") && !input_locked() &&
        sparse_damage(&x,&y,&w,&h);
    if(sparse && !w) return 1;
    updated=current;
    int small=!resized && w*h<=CUR_W*CUR_H/16;
    if(small && !owed_w && want && !busy && !input_locked()) {
        int l=x,t=y,cols=w,rows=h,before=sequence;
        want=0;
        if((!sparse && !stage_tile(l,t,cols,rows)) || settle_piece()<0) {
            restart=1;
            reference=0;
            return 0;
        }
        x=l;y=t;w=cols;h=rows;
        if(sequence!=before) {
            owed_x=l;owed_y=t;owed_w=cols;owed_h=rows;
            return 1;
        }
    } else if(small && owed_w) {
        int l=x<owed_x ? x : owed_x,t=y<owed_y ? y : owed_y;
        int r=x+w>owed_x+owed_w ? x+w : owed_x+owed_w;
        int b=y+h>owed_y+owed_h ? y+h : owed_y+owed_h;
        if((r-l)*(b-t)<=2*(w*h+owed_w*owed_h) && (r-l)*(b-t)<=CUR_W*CUR_H/16) {
            x=l;y=t;w=r-l;h=b-t;
        } else {  // Too far apart to merge.
            int nx=x,ny=y,nw=w,nh=h;
            if(!send_staged(owed_x,owed_y,owed_w,owed_h)) {
                restart=1;
                reference=0;
                return 0;
            }
            x=nx;y=ny;w=nw;h=nh;
        }
        owed_w=0;
    }
    unsigned char *tile=NULL;
    if(small) {
        double cost=density*w*h;
        // While busy, look at the pixels only now and then.
        int look=!busy || current-measured>=250;
        for(int pass=0;pass<2;pass++) {
            if(look) {
                if((!sparse && !stage_tile(x,y,w,h)) || !(tile=read_tile())) {
                    restart=1;
                    reference=0;
                    return 0;
                }
                cost=tile_cost((uint32_t*)tile,w,h,SIZE_MAX,NULL);
                density=cost/((double)w*h);
                measured=current;
            }
            if(pass || spend(cost,current) || tile) break;
            look=1;  // Quiet again: this one goes out lossless after all.
        }
        if(busy) tile=NULL;
    }
    if(tile) {
        record_tile(tile,(size_t)w*h*4);
    } else {
        x=y=0;w=CUR_W;h=CUR_H;
        reference=owed_w=want=0;
        restart=1;
        input_texture=stage_window(width,height);
        if(!input_texture) return 0;
        if((!enc && !open_encoder()) || (!resource && !register_pixels()) || !video()) {
            close_encoder();
            return 0;
        }
        reference=1;
        lossy=UINT32_MAX;
        lossy_row=0;
    }
    sequence++;
    if(fflush(stdout)) exit(1);
    return 1;
}
// After each capture: milliseconds until cleanup may start, zero to stop it,
// or -1 when a running cleanup may continue: small updates are lossless and
// already staged, so later pieces include them.
int settle_arm(void) {
    static int enabled=-1;
    if(enabled<0) {
        const char *s=getenv("DR_SETTLE");
        enabled=!s || strcmp(s,"0");
    }
    if(!restart) return -1;
    restart=0;
    return enabled && reference && sequence && lossy ? SETTLE_WAIT : 0;
}
// Send one lossless piece of the last video frame. Returns milliseconds until
// the next piece, zero when no cell is left, or -1 on failure. Pixels come
// from the staged image, never from a buffer the app may be changing.
static int settle_piece(void) {
    int cw=(CUR_W/COLS+15)&~15,ch=(CUR_H/ROWS+15)&~15,cell=0;
    for(;cell<COLS*ROWS;cell++) {
        if(!(lossy&(1u<<cell))) continue;
        x=cell%COLS*cw;
        y=cell/COLS*ch;
        if(x<CUR_W && y<CUR_H) break;
        lossy&=~(1u<<cell);  // Rounding up can push the last cells outside.
    }
    if(cell==COLS*ROWS) return 0;
    w=x+cw>CUR_W ? CUR_W-x : cw;
    int full=y+ch>CUR_H ? CUR_H-y : ch,rows;
    y+=lossy_row;
    h=full-lossy_row;
    if(!read_staged()) { reference=0; return -1; }
    // At most 25 ms of link time per record, and below the bridge's audio mark.
    size_t limit=bitrate/8/40;
    if(limit>160000) limit=160000;
    unsigned char *tile=tile_buffer((size_t)w*h*4);
    // Start with the earliest possible cutoff (all pixels fresh), then
    // project the cutoff from observed cost so flat cells finish in two reads.
    size_t cost=0;
    rows=0;
    int end=(limit-1)/(5*w+w/50);
    while(rows<h && cost<limit) {
        end=(end&~15)+16;
        if(end>h) end=h;
        if(!read_rows(tile,rows,end-rows)) { reference=0; return -1; }
        cost+=scan_rows((uint32_t*)tile,w,end,limit-cost,&rows);
        end=(limit-1)*rows/cost;
    }
    h=rows;
    size_t raw=(size_t)w*h*4;
    if(cost>raw) cost=raw;
    record_tile(tile,raw);
    sequence++;
    if(fflush(stdout)) exit(1);
    lossy_row+=h;
    if(lossy_row>=full) { lossy_row=0; lossy&=~(1u<<cell); }
    if(!lossy) return 0;
    // Use at most half of the encoder's current rate.
    int wait=(int)(cost*16000.0/bitrate)+1;
    if(wait<SETTLE_TICK) wait=SETTLE_TICK;
    rest=now()+wait;
    return wait;
}
// The link is backed up: no pieces for a while. A waiting update still goes out.
void settle_hold(void) {
    want=0;
    rest=now()+300;
}
// The cleanup timer. Returns milliseconds until it should run again, zero when
// the whole screen is exact, or -1 on failure.
int settle_tile(void) {
    if(!reference || !sequence || (!lossy && !owed_w)) return 0;
    double current=now(),quiet=current-updated;
    if(quiet<SETTLE_TICK) {
        // Updates may be too frequent for extra records: offer to swap one.
        if(lossy && current>=rest) want=1;
        return (int)(SETTLE_TICK-quiet)+1;
    }
    want=0;
    if(owed_w) {
        if(!send_staged(owed_x,owed_y,owed_w,owed_h)) { reference=0; return -1; }
        owed_w=0;
        return lossy ? SETTLE_TICK : 0;
    }
    if(input_locked()) return 500;
    if(current<rest) return (int)(rest-current)+1;
    return settle_piece();
}
int main(void) {
    init_output();
    dma=1;
    const char *ew=getenv("DR_WIDTH"), *eh=getenv("DR_HEIGHT");
    if(ew && eh) {
        out_w=clamp_dim(atoi(ew),640,7680);
        out_h=clamp_dim(atoi(eh),480,4320);
    }
    graphics_init();
    setup(NULL,0);
    display=wl_display_create();
    init_tile_zlib();
    int rc=run_app(display);
    finish_tile_zlib();
    wl_display_destroy_clients(display);
    wl_display_destroy(display);
    free(scratch);
    close_encoder();
    graphics_finish();
    if(rc || !sequence) return 1;
    puts("complete");
    return 0;
}
#else
int main(int argc,char **argv) {
    init_output();
    int shm_paced=argc==2 && !strcmp(argv[1],"--shm-paced");
    int dma_paced=argc==2 && !strcmp(argv[1],"--dma-paced");
    dma=dma_paced || (argc==2 && !strcmp(argv[1],"--dma"));
    int paced=shm_paced || dma_paced || (argc==2 && !strcmp(argv[1],"--paced"));
    int gpu=!dma && !shm_paced && (paced || (argc==2 && !strcmp(argv[1],"--gpu")));
    if(argc!=1 && !gpu && !shm_paced && !dma) return 2;
    int fds[2],status,lifetime[2];
    CHECK(pipe(lifetime));
    CHECK(socketpair(AF_UNIX,SOCK_STREAM,0,fds));
    pid_t child=fork();
    if(child<0) return 1;
    if(!child){
        close(lifetime[1]);close(fds[0]);
        if(dma) _exit(dma_scene(fds[1],paced));
        _exit(gpu ? gpu_scene(fds[1],lifetime[0],paced) : scene(fds[1],paced));
    }
    close(lifetime[0]);
    close(fds[1]);
    CUdevice dev;
    CUcontext ctx=NULL;
    display=wl_display_create();
    if(dma) dma_global(display);
    else {
        CHECK(cuInit(0));
        CHECK(cuDeviceGet(&dev,0));
        char bus[32];
        CHECK(cuDeviceGetPCIBusId(bus,sizeof bus,dev));
        fprintf(stderr,"CUDA device %s\n",bus);
        CHECK(cuDevicePrimaryCtxRetain(&ctx,dev));
        CHECK(cuCtxSetCurrent(ctx));
    }
    setup(ctx,gpu);
    if(gpu) wl_global_create(display,&gpu_interface,1,NULL,bind_gpu);
    else if(!dma) {
        if(!register_pixels()) exit(1);
        CHECK(wl_display_init_shm(display));
    }
    wl_global_create(display,&wl_compositor_interface,1,NULL,bind_comp);
    struct wl_listener end={.notify=done};
    wl_client_add_destroy_listener(wl_client_create(display,fds[0]),&end);
    wl_display_run(display);
    wl_display_destroy(display);
    free(scratch);
    if(resource) CHECK(api.nvEncUnregisterResource(enc,resource));
    CHECK(api.nvEncDestroyBitstreamBuffer(enc,bitstream));
    CHECK(api.nvEncDestroyEncoder(enc));
    if(gpu) {
        CHECK(cuEventDestroy(ready));
        CHECK(cuIpcCloseMemHandle(pixels));
        if(write(lifetime[1],"!",1)!=1) return 1;
    } else if(dma) graphics_finish();
    else CHECK(cuMemFree(pixels));
    close(lifetime[1]);
    if(!dma) CHECK(cuDevicePrimaryCtxRelease(dev));
    if(waitpid(child,&status,0)!=child || status || sequence!=(paced?FRAMES+3:63)) return 1;
    puts("complete");
    return 0;
}
#endif
