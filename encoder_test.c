// Runs the production capture path against a scripted encoder. No GPU needed.
#include <wayland-server.h>
#include "gpu.h"
static double clock_ms=1000;
static double test_now(void) { return clock_ms; }
#define now test_now
#define main probe_main
#include "probe.c"
#undef main
#include <assert.h>
static int fail_at,calls,opened,closed,reconfigured;
static uint32_t rate;
static GUID last_codec;
static NVENCSTATUS NVENCAPI f_open(NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS *p,void **e) { opened++; *e=&opened; return 0; }
static NVENCSTATUS NVENCAPI f_preset(void *e,GUID a,GUID b,NV_ENC_TUNING_INFO t,NV_ENC_PRESET_CONFIG *p) {
    last_codec=a; p->presetCfg.rcParams.vbvBufferSize=6000000; return 0; }
static NVENCSTATUS NVENCAPI f_init(void *e,NV_ENC_INITIALIZE_PARAMS *p) { rate=p->encodeConfig->rcParams.averageBitRate; return 0; }
static NVENCSTATUS NVENCAPI f_buf(void *e,NV_ENC_CREATE_BITSTREAM_BUFFER *p) { p->bitstreamBuffer=&calls; return 0; }
static NVENCSTATUS NVENCAPI f_reg(void *e,NV_ENC_REGISTER_RESOURCE *p) { p->registeredResource=&calls; return 0; }
static NVENCSTATUS NVENCAPI f_map(void *e,NV_ENC_MAP_INPUT_RESOURCE *p) { p->mappedResource=&calls; return 0; }
static int idr;
static NVENCSTATUS NVENCAPI f_encode(void *e,NV_ENC_PIC_PARAMS *p) {
    idr=!!(p->encodePicFlags&NV_ENC_PIC_FLAG_FORCEIDR);
    return ++calls==fail_at ? NV_ENC_ERR_DEVICE_NOT_EXIST : 0; }
static NVENCSTATUS NVENCAPI f_lock(void *e,NV_ENC_LOCK_BITSTREAM *p) { p->bitstreamBufferPtr="base"; p->bitstreamSizeInBytes=4; return 0; }
static NVENCSTATUS NVENCAPI f_ptr(void *e,void *p) { return 0; }
static NVENCSTATUS NVENCAPI f_close(void *e) { closed++; return 0; }
static NVENCSTATUS NVENCAPI f_change(void *e,NV_ENC_RECONFIGURE_PARAMS *p) {
    reconfigured++; rate=p->reInitEncodeParams.encodeConfig->rcParams.averageBitRate;
    assert(p->reInitEncodeParams.encodeConfig->rcParams.vbvBufferSize==rate/10); return 0; }
NVENCSTATUS NVENCAPI NvEncodeAPICreateInstance(NV_ENCODE_API_FUNCTION_LIST *f) {
    f->nvEncOpenEncodeSessionEx=f_open; f->nvEncGetEncodePresetConfigEx=f_preset;
    f->nvEncInitializeEncoder=f_init; f->nvEncCreateBitstreamBuffer=f_buf;
    f->nvEncRegisterResource=f_reg; f->nvEncMapInputResource=f_map; f->nvEncEncodePicture=f_encode;
    f->nvEncLockBitstream=f_lock; f->nvEncUnlockBitstream=f_ptr; f->nvEncUnmapInputResource=f_ptr;
    f->nvEncUnregisterResource=f_ptr; f->nvEncDestroyBitstreamBuffer=f_ptr;
    f->nvEncDestroyEncoder=f_close; f->nvEncReconfigureEncoder=f_change;
    return 0;
}
// A model of the screen: what the app drew, what was staged for the encoder,
// and what the viewer shows after parsing the real records. Video is lossy.
static int locked,stage_ok=1,from_staged,sparse_on,reads;
static size_t read_bytes;
static uint32_t client[W*H],staged[W*H],viewer[W*H];
static FILE *in;
static struct { char kind,wire; int x,y,w,h; size_t size; } got;
static int records;
struct gbm_device *graphics_init(void) { return NULL; }
void graphics_finish(void) {}
void display_resize(int a,int b) { (void)a; (void)b; }
static void put(uint32_t *dst,const uint32_t *src,int l,int t,int cols,int rows) {
    for(int j=t;j<t+rows;j++) memcpy(dst+j*CUR_W+l,src+j*CUR_W+l,cols*4);
}
GLuint stage_window(int a,int b) { if(stage_ok) put(staged,client,0,0,CUR_W,CUR_H); return stage_ok; }
int read_staged(void) { return from_staged=1; }
int stage_tile(int l,int t,int a,int b) { put(staged,client,l,t,a,b); return read_staged(); }
int sparse_damage(int *a,int *b,int *c,int *d2) {
    if(!sparse_on) return 0;
    int l=CUR_W,t=CUR_H,rr=0,bb=0;
    for(int j=0;j<CUR_H;j++) for(int i=0;i<CUR_W;i++) if(client[j*CUR_W+i]!=staged[j*CUR_W+i]) {
        if(i<l) l=i;
        if(j<t) t=j;
        if(i>=rr) rr=i+1;
        if(j>=bb) bb=j+1;
    }
    if(!rr) { *c=*d2=0; return 1; }
    if((rr-l)*(bb-t)>65536 || (rr-l)*(bb-t)>CUR_W*CUR_H/16) return 0;
    *a=l; *b=t; *c=rr-l; *d2=bb-t;
    return stage_tile(l,t,rr-l,bb-t);
}
void dma_global(struct wl_display *p) {}
GLuint dma_texture(struct wl_resource *b) { return 0; }
GLuint stage_texture(void) { return 0; }
int input_locked(void) { return locked; }
int run_app(struct wl_display *p) { return 0; }
// Tiles must never come straight from the app's buffer, which may be changing.
void glReadPixels(GLint l,GLint t,GLsizei c,GLsizei r2,GLenum f,GLenum type,void *p) {
    assert(from_staged);
    reads++;
    read_bytes+=(size_t)c*r2*4;
    for(int j=0;j<r2;j++) memcpy((uint32_t*)p+j*c,staged+(t+j)*CUR_W+l,c*4);
}
GLenum glGetError(void) { return 0; }

// Apply everything sent so far, checking the viewer's own record limits.
static void view(void) {
    static int next;
    char line[128];
    fflush(stdout);
    clearerr(in);
    while(fgets(line,sizeof line,in)) {
        if(!strcmp(line,"reset\n")) { next=0; continue; }
        int seq;
        assert(sscanf(line,"%d %c %d %d %d %d %zu",&seq,&got.kind,&got.x,&got.y,&got.w,&got.h,&got.size)==7);
        assert(seq==next++);
        records++;
        got.wire=got.kind;
        if(got.kind=='T' || got.kind=='Z') {
            assert(seq>0 && got.x>=0 && got.y>=0 && got.w>0 && got.h>0 && got.x+got.w<=CUR_W &&
                   got.y+got.h<=CUR_H && got.w*got.h<=CUR_W*CUR_H/16);
            size_t raw=(size_t)got.w*got.h*4;
            static unsigned char data[W*H/4],decoded[W*H/4];
            assert(got.size<=raw && fread(data,1,got.size,in)==got.size);
            if(got.kind=='Z') {
                uLongf len=raw;
                assert(raw>=4096 && got.size<raw);
                assert(uncompress(decoded,&len,data,got.size)==Z_OK && len==raw);
                got.kind='T';
                got.size=raw;
            }
            assert(got.size==raw);
            const unsigned char *pixels=got.wire=='Z' ? decoded : data;
            for(int j=0;j<got.h;j++) memcpy(viewer+(got.y+j)*CUR_W+got.x,pixels+j*got.w*4,got.w*4);
        } else {
            char base[4];
            assert(!got.x && !got.y && got.w==CUR_W && got.h==CUR_H && fread(base,1,4,in)==4);
            for(int i=0;i<CUR_W*CUR_H;i++) viewer[i]=staged[i]^0x010101;
        }
    }
}
static int exact(void) { view(); return !memcmp(viewer,client,(size_t)CUR_W*CUR_H*4); }
static uint32_t noise(void) { static uint32_t v=1; v=v*1664525+1013904223; return v>>8; }
static void draw(int l,int t,int a,int b,int noisy) {
    uint32_t flat=noise();
    for(int j=t;j<t+b;j++) for(int i=l;i<l+a;i++) client[j*CUR_W+i]=noisy ? noise() : flat;
}
static int edit(int l,int t,int a,int b,int noisy) {
    draw(l,t,a,b,noisy);
    return app_frame(CUR_W,CUR_H,l,t,l+a,t+b);
}
static int motion(void) { return edit(0,0,CUR_W,CUR_H,0); }

// Run the cleanup timer once, then let the time it asked for pass.
static int tick(void) { int ms=settle_tile(); if(ms>0) clock_ms+=ms; return ms; }

static void settle_test(void) {
    // After motion the whole screen arrives as lossless tiles.
    reset_stream();
    sequence=0; lossy=0;
    draw(0,0,CUR_W,CUR_H,0);
    draw(100,100,900,700,1);
    assert(app_frame(CUR_W,CUR_H,0,0,CUR_W,CUR_H) && settle_arm()==SETTLE_WAIT && settle_arm()==-1);
    assert(!exact());
    int ms,count=0;
    double elapsed=0;
    do {
        records=0;
        if(!count) clock_ms+=SETTLE_WAIT;
        ms=tick();
        view();
        assert(ms>=0 && records<=1);
        count+=records;
        assert(got.kind=='T' && (!ms || ms>=SETTLE_TICK));
        elapsed+=ms;
    } while(ms);
    assert(exact() && count>=32);
    // 900x700 random pixels must take their time: half of the link at most.
    assert(elapsed>=900*700*4*16000.0/bitrate*.9);
    // A clean screen is not sent again.
    records=0;
    assert(settle_tile()==0 && (view(),records==0));

    // Damage in the middle: the edit goes out first, the rest carries on
    // without a new quiet period, and nothing older ever covers it.
    clock_ms+=1000;
    assert(motion() && settle_arm()==SETTLE_WAIT);
    clock_ms+=SETTLE_WAIT;
    for(int i=0;i<5;i++) assert(tick()>0);
    assert(edit(0,0,200,200,0) && settle_arm()==-1);
    assert(edit(3000,1300,200,100,0) && settle_arm()==-1);
    view();
    records=0;
    while(tick()) {}
    view();
    assert(records==27 && exact());
    // A new video frame starts it over, and an unchanged commit does not.
    clock_ms+=1000;
    assert(motion() && settle_arm()==SETTLE_WAIT);
    clock_ms+=SETTLE_WAIT;
    for(int i=0;i<5;i++) assert(tick()>0);
    clock_ms+=16;
    assert(motion() && settle_arm()==SETTLE_WAIT);
    assert(app_frame(CUR_W,CUR_H,0,0,0,0) && settle_arm()==-1);
    view();
    records=0;
    clock_ms+=SETTLE_WAIT;
    while(tick()) {}
    view();
    assert(records==32 && exact());

    // At the lowest rate no single record holds the link for long.
    set_bitrate(4000000);
    clock_ms+=5000;
    draw(0,0,CUR_W,CUR_H,1);
    assert(app_frame(CUR_W,CUR_H,0,0,CUR_W,CUR_H) && settle_arm()==SETTLE_WAIT);
    clock_ms+=SETTLE_WAIT;
    for(int i=0;i<20;i++) {
        size_t before=read_bytes;
        ms=tick();
        view();
        assert(got.size<=864*16*4 && ms>=got.size*.7*16000/4000000);
        // Dense pieces should never read ahead into the next record.
        assert(read_bytes-before==got.size);
    }
    set_bitrate(60000000);
    // A lost encoder leaves nothing to clean up from.
    clock_ms+=1000;
    fail_at=calls+1;
    assert(!motion() && settle_arm()==0 && settle_tile()==0);
    reset_stream();
    assert(motion() && idr && settle_arm()==SETTLE_WAIT);
    fprintf(stderr,"Lossless cleanup: start, pacing, cancel, order and rate passed\n");
}

// The event loop in miniature: small updates every `gap` ms while the cleanup
// timer runs. Every update must show within a frame or so, the cleanup must
// finish anyway, and fast updates must not bring extra records. Returns the
// time cleanup took.
static double through(double gap,int far) {
    clock_ms+=5000;
    assert(motion());
    view();
    int ms=settle_arm(),updates=0;
    assert(ms==SETTLE_WAIT);
    double start=clock_ms,next=start+gap,timer=start+ms,late=0;
    records=0;
    while(timer) {
        assert(clock_ms-start<5000);
        if(next<=timer) {
            clock_ms=next;
            next+=gap;
            // A spinner, or a spinner and typing at opposite ends.
            if(far && updates&1) assert(edit(3000,1300,16,24,0));
            else assert(edit(200,150,48,48,1));
            updates++;
            assert(settle_arm()==-1);
        } else {
            clock_ms=timer;
            ms=settle_tile();
            assert(ms>=0);
            timer=ms ? timer+ms : 0;
        }
        view();
        assert(got.kind=='T');
        // What was drawn is on screen, or has been missing only briefly.
        int shown=1;
        for(int j=150;j<198;j++) shown&=!memcmp(viewer+j*CUR_W+200,client+j*CUR_W+200,48*4);
        for(int j=1300;far && j<1324;j++) shown&=!memcmp(viewer+j*CUR_W+3000,client+j*CUR_W+3000,16*4);
        if(shown) late=0;
        else if(!late) late=clock_ms;
        assert(!late || clock_ms-late<=SETTLE_TICK+1);
    }
    assert(exact());
    // At 60 updates a second each piece replaces an update.
    if(gap<SETTLE_TICK && !far) assert(records<=updates+1);
    else assert(records>=updates+32);
    return clock_ms-start;
}
static void through_test(void) {
    double typing=through(100,0),spinner=through(1000/30.0,0),fast=through(1000/60.0,0);
    through(1000/60.0,1);
    // Motion while an update is still waiting: nothing older follows it.
    clock_ms+=5000;
    assert(motion() && settle_arm()==SETTLE_WAIT);
    clock_ms+=SETTLE_WAIT;
    for(int i=0;i<200 && !owed_w;i++) {
        assert(edit(200,150,48,48,1));
        clock_ms+=10;
        settle_tile();
    }
    assert(owed_w && motion() && !owed_w && settle_arm()==SETTLE_WAIT);
    view();
    assert(got.kind=='V');
    records=0;
    clock_ms+=SETTLE_WAIT;
    while(tick()) {}
    assert(exact() && records==32);
    // So does a restart, which drops the waiting update with everything else.
    clock_ms+=1000;
    assert(motion() && settle_arm()==SETTLE_WAIT);
    clock_ms+=SETTLE_WAIT;
    for(int i=0;i<200 && !owed_w;i++) {
        assert(edit(200,150,48,48,1));
        clock_ms+=10;
        settle_tile();
    }
    assert(owed_w);
    reset_stream();
    assert(settle_tile()==0 && app_frame(CUR_W,CUR_H,0,0,CUR_W,CUR_H) && idr && !owed_w);
    assert(settle_arm()==SETTLE_WAIT);
    clock_ms+=SETTLE_WAIT;
    while(tick()) {}
    assert(exact());
    fprintf(stderr,"Cleanup through small updates: done in %.0f ms at 10, %.0f at 30 and %.0f at 60 a second\n",
            typing,spinner,fast);
}

// Pausing cleanup must not also pause the update that made room for a piece.
static void hold_test(void) {
    for(int lock=0;lock<2;lock++) {
        clock_ms+=5000;
        assert(motion() && settle_arm()==SETTLE_WAIT);
        clock_ms+=SETTLE_WAIT;
        for(int i=0;i<200 && !owed_w;i++) {
            assert(edit(200,150,48,48,1));
            clock_ms+=10;
            settle_tile();
        }
        assert(owed_w);
        view();
        records=0;
        double start=clock_ms,shown=0;
        if(lock) locked=1;
        else settle_hold();
        while(clock_ms-start<290) {
            assert(tick()>0);
            view();
            if(records && !shown) shown=clock_ms-start;
        }
        assert(records==1 && got.x==200 && got.y==150 && got.w==48 && shown<=2*(SETTLE_TICK+1));
        // Nothing gives up its place during the pause.
        for(int i=0;!lock && i<4;i++) { settle_hold(); assert(edit(200,150,48,48,1) && !owed_w); clock_ms+=10; settle_tile(); }
        locked=0;
        while(tick()) {}
        assert(exact());
    }
    fprintf(stderr,"A pause holds back cleanup but not updates\n");
}

static void busy_test(void) {
    clock_ms+=5000;
    assert(motion());
    int before=calls;
    // Typing and a blinking cursor stay lossless, even on the slowest link.
    set_bitrate(4000000);
    for(int i=0;i<200;i++) {
        clock_ms+=100;
        assert(edit(200+i*8,400,160,24,0));
        view();
        assert(got.kind=='T');
    }
    set_bitrate(60000000);
    clock_ms+=5000;
    // A noisy 640x480 video at 30 FPS becomes video frames, without an IDR.
    int video_at=-1,start=reads;
    for(int i=0;i<90;i++) {
        clock_ms+=1000/30.0;
        assert(edit(1000,500,640,480,1));
        view();
        if(got.kind=='V' && video_at<0) video_at=i;
        assert(video_at<0 || (got.kind=='V' && !idr));
    }
    assert(video_at>=1 && video_at<=2 && calls-before==90-video_at);
    assert(reads-start<=video_at+1+90/7);  // Only an occasional look at the pixels.
    // A short gap does not switch back; half a second does.
    clock_ms+=150;
    assert(edit(1000,500,640,480,1) && (view(),got.kind=='V'));
    clock_ms+=700;
    assert(edit(300,300,16,32,0) && (view(),got.kind=='T'));
    assert(settle_arm()==SETTLE_WAIT);
    while(tick()) {}
    assert(exact());
    // Small edits after a video ends also bring tiles back without a pause.
    for(int i=0;i<30;i++) { clock_ms+=33; assert(edit(1000,500,640,480,1)); }
    int back=-1;
    for(int i=0;i<40 && back<0;i++) { clock_ms+=33; assert(edit(300,300,16,32,0)); view(); if(got.kind=='T') back=i*33; }
    assert(back>=300 && back<=900);
    fprintf(stderr,"Busy regions: video after %d tiles, lossless again after %d ms passed\n",video_at,back);
}

// Random edits, motion, cleanup and rates. Every pixel the viewer shows must
// match the staged image unless its cell is still waiting for cleanup or it
// belongs to the one update that made room for a piece.
static void fuzz_test(void) {
    assert(setenv("DR_SPARSE","1",1)==0);
    int sizes[][2]={{640,480},{1920,1080},{1504,976},{800,592}},cleaned=0,swaps=0;
    for(int n=0;n<4000;n++) {
        if(n%1000==0) {
            sparse_on=n%2000==0;
            set_resolution(sizes[n/1000][0],sizes[n/1000][1]);
            assert(settle_tile()==0);
            reset_stream();
            assert(motion());
            settle_arm();
        }
        clock_ms+=noise()%(noise()&1 ? 120 : 20);
        int op=noise()%16,a=1+noise()%(CUR_W/4),b=1+noise()%(CUR_H/4);
        int l=noise()%(CUR_W-a),t=noise()%(CUR_H-b);
        if(op==0) assert(motion());
        else if(op==1) { draw(l,t,a,b,op&1); assert(app_frame(CUR_W,CUR_H,0,0,CUR_W,CUR_H)); }
        else if(op==2) set_bitrate(4000000+noise()%50000000);
        else if(op<6) assert(edit(l,t,a,b,noise()&1));
        else {
            // Usually one piece, sometimes all of it. Finished means exact.
            int ms=tick();
            while(op==15 && ms) ms=tick();
            if(!ms) { assert(exact()); cleaned++; }
        }
        settle_arm();
        view();
        swaps+=!!owed_w;
        int cw=(CUR_W/COLS+15)&~15,ch=(CUR_H/ROWS+15)&~15;
        assert(!memcmp(staged,client,(size_t)CUR_W*CUR_H*4));
        for(int j=0;j<CUR_H;j++) for(int c=0;c<COLS && c*cw<CUR_W;c++) {
            int cols=c*cw+cw>CUR_W ? CUR_W-c*cw : cw;
            if(lossy&(1u<<(j/ch*COLS+c))) continue;
            for(int i=c*cw;i<c*cw+cols;i++) assert(viewer[j*CUR_W+i]==staged[j*CUR_W+i] ||
                (owed_w && i>=owed_x && i<owed_x+owed_w && j>=owed_y && j<owed_y+owed_h));
        }
    }
    assert(cleaned>20 && swaps>20);
    fprintf(stderr,"Random edits: 4000 steps, %d finished cleanups, no stale pixels\n",cleaned);
}

static void check_tile(const uint32_t *tile,int width,int height,char kind) {
    x=y=0; w=width; h=height;
    record_tile(tile,w*h*4);
    sequence++;
    view();
    assert(got.wire==kind && got.w==w && got.h==h);
    for(int j=0;j<h;j++) assert(!memcmp(viewer+j*CUR_W,tile+j*w,w*4));
}

static void tile_test(void) {
    uint32_t tile[64*64]={0};
    setenv("DR_TILE_ZLIB","0",1);
    init_tile_zlib();
    check_tile(tile,64,64,'T');
    finish_tile_zlib();

    unsetenv("DR_TILE_ZLIB");
    init_tile_zlib();
    check_tile(tile,32,31,'T');
    check_tile(tile,32,32,'Z');
    check_tile(tile,64,64,'Z');
    // Use all four bytes per pixel to avoid a compressible alpha channel.
    uint32_t v=1;
    for(int j=0;j<64*64;j++) {
        v=v*1664525+1013904223;
        tile[j]=v;
    }
    check_tile(tile,64,64,'T');
    memset(tile,0x55,sizeof tile);
    check_tile(tile,64,64,'Z');
}

int main(void) {
    char path[]="/tmp/dr-encoder.XXXXXX";
    int fd=mkstemp(path);
    if(fd<0 || !freopen(path,"w",stdout) || !(in=fopen(path,"r"))) return 1;
    init_output();
    close(fd);
    unlink(path);
    dma=1;
    setup(NULL,0);
    assert(opened==1 && rate==60000000);
    assert(app_frame(W,H,0,0,W,H) && idr && sequence==1);
    assert(app_frame(W,H,0,0,W,H) && !idr);
    assert(app_frame(W,H,0,0,16,16) && calls==2 && sequence==3);
    set_bitrate(30000000);
    assert(reconfigured==1 && rate==30000000);
    set_bitrate(30000000); set_bitrate(1); set_bitrate(4000000000u);
    assert(reconfigured==1 && bitrate==30000000);
    // An encoder error reports failure, then a fresh one starts from an IDR
    // at the current rate.
    fail_at=calls+1;
    assert(!app_frame(W,H,0,0,W,H) && closed==1 && !enc && !resource);
    set_bitrate(20000000);
    assert(reconfigured==1);
    reset_stream();
    assert(app_frame(W,H,0,0,W,H) && idr && opened==2 && rate==20000000);
    // A failed GPU copy keeps the encoder but sends nothing.
    stage_ok=0;
    assert(!app_frame(W,H,0,0,W,H) && closed==1 && sequence==1);
    stage_ok=1;
    assert(app_frame(W,H,0,0,W,H) && !idr && opened==2);
    // Live codec switching closes the current encoder and reopens with the new GUID.
    assert(!memcmp(&last_codec,&NV_ENC_CODEC_HEVC_GUID,sizeof last_codec));
    assert(set_codec(1)==1 && closed==2 && !enc && set_codec(1)==0);
    reset_stream();
    assert(app_frame(W,H,0,0,W,H) && idr && opened==3);
    assert(!memcmp(&last_codec,&NV_ENC_CODEC_AV1_GUID,sizeof last_codec));
    assert(set_codec(0)==1 && closed==3 && !enc);
    reset_stream();
    assert(app_frame(W,H,0,0,W,H) && idr && opened==4);
    assert(!memcmp(&last_codec,&NV_ENC_CODEC_HEVC_GUID,sizeof last_codec));
    fprintf(stderr,"Encoder recovery, bitrate and codec changes passed\n");
    fail_at=0;
    view();
    tile_test();
    set_bitrate(60000000);
    settle_test();
    through_test();
    hold_test();
    busy_test();
    fuzz_test();
    free(scratch);
    finish_tile_zlib();
}
