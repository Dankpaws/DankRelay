// Run the production comparison against a synthetic GL framebuffer.
#define APP_TEST
#include "display.c"
#include <assert.h>

int out_w=W,out_h=H;

static void pixel(int x,int y,int channel,unsigned char value) {
    unsigned char rgba[]={0,0,0,255};
    rgba[channel]=value;
    glBindTexture(GL_TEXTURE_2D,texture);
    glTexSubImage2D(GL_TEXTURE_2D,0,x,y,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
}

static void check_box(int left,int top,int width,int height) {
    int x=0,y=0,w=CUR_W,h=CUR_H;
    int found=sparse_damage(&x,&y,&w,&h);
    CHECK(glGetError());
    if(width<0) { assert(!found); return; }
    assert(found && w==width && h==height && x==left && y==top);
}

static void check_staged(void) {
    size_t bytes=(size_t)CUR_W*CUR_H*4;
    unsigned char *pixels=malloc(2*bytes);
    assert(pixels);
    glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
    glReadPixels(0,0,CUR_W,CUR_H,GL_RGBA,GL_UNSIGNED_BYTE,pixels);
    assert(read_staged());
    glReadPixels(0,0,CUR_W,CUR_H,GL_RGBA,GL_UNSIGNED_BYTE,pixels+bytes);
    CHECK(glGetError());
    assert(!memcmp(pixels,pixels+bytes,bytes));
    free(pixels);
}

static void resize(int width,int height) {
    out_w=width; out_h=height;
    display_resize(width,height);
    assert(!snapshot_current && !read_staged());
    assert(stage_window(width,height));
    check_staged();
}

static void check_imports(void) {
    struct gbm_device *device=graphics_init();
    struct gbm_bo *bo[2];
    for(int i=0;i<2;i++) {
        bo[i]=gbm_bo_create(device,W,H,GBM_FORMAT_XRGB8888,GBM_BO_USE_RENDERING);
        assert(bo[i]);
        texture_from_fd(gbm_bo_get_fd(bo[i]),gbm_bo_get_stride(bo[i]),gbm_bo_get_modifier(bo[i]));
        glClearColor(i,0,0,1);
        glClear(GL_COLOR_BUFFER_BIT);
        glFinish();
    }
    GLuint original=texture,attachment=fbo;
    for(int i=0;i<4;i++) {
        struct gbm_bo *b=bo[i%2];
        texture_from_fd(gbm_bo_get_fd(b),gbm_bo_get_stride(b),gbm_bo_get_modifier(b));
        assert(texture==original && fbo==attachment);
        assert(stage_window(W,H) && read_staged());
        unsigned char rgba[4];
        glReadPixels(0,0,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
        assert(rgba[0]==255*(i%2));
        check_box(0,0,0,0);
        if(i==1) display_resize(W,H);
    }
    // A smaller image must replace the attachment and clear the old border.
    struct gbm_bo *small=gbm_bo_create(device,640,480,GBM_FORMAT_ARGB8888,GBM_BO_USE_RENDERING);
    assert(small);
    assert(import_window(gbm_bo_get_fd(small),640,480,GBM_FORMAT_ARGB8888,0,
                         gbm_bo_get_stride(small),gbm_bo_get_modifier(small)));
    glClearColor(0,1,0,1);
    glClear(GL_COLOR_BUFFER_BIT);
    assert(stage_window(640,480) && read_staged());
    unsigned char edge[8];
    glReadPixels(639,479,2,1,GL_RGBA,GL_UNSIGNED_BYTE,edge);
    assert(edge[1]==255 && !edge[4] && !edge[5] && !edge[6] && !edge[7]);
    gbm_bo_destroy(small);
    assert(!import_window(-1,W,H,GBM_FORMAT_XRGB8888,0,0,0));
    assert(!texture && !fbo);
    texture_from_fd(gbm_bo_get_fd(bo[0]),gbm_bo_get_stride(bo[0]),gbm_bo_get_modifier(bo[0]));
    assert(stage_window(W,H));
    check_box(0,0,0,0);
    for(int i=0;i<2;i++) gbm_bo_destroy(bo[i]);
    graphics_finish();
    puts("DMA-BUF: alternating imports, resize, rejection and recovery passed");
}

int main(void) {
    graphics_init();
    glGenTextures(1,&texture);
    glBindTexture(GL_TEXTURE_2D,texture);
    glTexStorage2D(GL_TEXTURE_2D,1,GL_RGBA8,W,H);
    glClearTexImage(texture,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
    glGenFramebuffers(1,&fbo);
    glBindFramebuffer(GL_FRAMEBUFFER,fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,texture,0);
    GLuint original=stage_window(W,H);
    assert(original);
    check_box(0,0,0,0);
    pixel(7,7,3,255);
    check_box(0,0,0,0);
    pixel(0,0,0,1);
    check_box(0,0,16,16);
    check_box(0,0,0,0);
    pixel(W-1,0,1,1);
    check_box(W-16,0,16,16);
    pixel(0,H-1,2,1);
    check_box(0,H-16,16,16);
    pixel(W-1,H-1,0,255);
    check_box(W-16,H-16,16,16);
    pixel(15,31,0,1);
    pixel(16,32,0,1);
    check_box(0,16,32,32);
    pixel(160,160,0,1);
    pixel(415,415,0,1);
    check_box(160,160,256,256);
    check_staged();

    // One extra column of blocks exceeds the limit. A late producer write
    // must not appear until the next stage_window, even with audit enabled.
    pixel(160,160,0,2);
    pixel(416,415,0,2);
    check_box(0,0,-1,0);
    pixel(W-1,H-1,1,255);
    assert(stage_window(W,H)==original);
    pixel(W-1,H-1,0,255);
    check_staged();
    pixel(160,160,0,3);
    assert(stage_window(W,H)==original);
    check_staged();
    check_box(0,0,0,0);

    pixel(0,0,0,2);
    pixel(W-1,H-1,0,0);
    check_box(0,0,-1,0);
    pixel(320,320,0,9);
    assert(stage_tile(320,320,16,16));
    unsigned char rgba[4];
    glReadPixels(320,320,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
    assert(rgba[0]==9 && !snapshot_current);
    assert(stage_window(W,H)==original);
    check_staged();
    check_box(0,0,0,0);

    pixel(0,0,0,3);
    pixel(W-1,H-1,0,1);
    check_box(0,0,-1,0);
    resize(639,479);
    check_box(0,0,-1,0);
    resize(640,480);
    check_box(0,0,0,0);
    pixel(639,479,2,1);
    check_box(624,464,16,16);
    check_staged();
    resize(W,H);
    check_box(0,0,0,0);
    graphics_finish();
    check_imports();
    puts("GPU diff: unchanged, alpha, RGB, edges, size limit, snapshot fallback, tiles and resize passed");
}
