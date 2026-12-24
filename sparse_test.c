// Run the production comparison against a synthetic GL framebuffer.
#include "display.c"
#include <assert.h>

static void pixel(int x,int y,unsigned char value) {
    unsigned char rgba[]={value,0,0,255};
    glBindTexture(GL_TEXTURE_2D,texture);
    glTexSubImage2D(GL_TEXTURE_2D,0,x,y,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
}

static void check_box(int left,int top,int width,int height) {
    int x=0,y=0,w=W,h=H;
    glBindFramebuffer(GL_READ_FRAMEBUFFER,fbo);
    int found=sparse_damage(&x,&y,&w,&h);
    if(width<0) { assert(!found); return; }
    assert(found && w==width && h==height && x==left && y==top);
    if(w) {
        unsigned char rgba[4];
        glReadPixels(x,y,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
        assert(rgba[0]==1);
    }
    CHECK(glGetError());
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
    stage_window(W,H);
    check_box(0,0,0,0);
    pixel(0,0,1);
    check_box(0,0,16,16);
    check_box(0,0,0,0);
    pixel(W-16,H-16,1);
    pixel(W-1,H-1,255);
    check_box(W-16,H-16,16,16);
    pixel(160,160,1);
    pixel(415,415,1);
    check_box(160,160,256,256);
    pixel(0,0,2);
    pixel(W-1,H-1,0);
    check_box(0,0,-1,0);
    stage_window(W,H);
    check_box(0,0,0,0);
    // An ordinary damage tile keeps the staged image equal to the client's.
    pixel(320,320,9);
    assert(stage_tile(320,320,16,16));
    unsigned char rgba[4];
    glReadPixels(320,320,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
    assert(rgba[0]==9);
    check_box(0,0,0,0);
    graphics_finish();
    puts("GPU diff: unchanged, one-level RGB change, edges, size limit, full fallback, staged tiles passed");
}
