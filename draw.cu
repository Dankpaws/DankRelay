// The client only sends draw parameters to the GPU.
extern "C" __global__ void draw(unsigned *base,int stride,int i) {
    int x=blockIdx.x*blockDim.x+threadIdx.x;
    int y=blockIdx.y*blockDim.y+threadIdx.y;
    if (x>=3440 || y>=1440) return;
    if(i==2) {
        if(x>=3424 && y>=1408 && (y<1411 || y>=1437 || (x>=3430 && x<3434)))
            base[y*stride+x]=0xffffffff;
        return;
    }
    unsigned gray=((x+32*i)/128)%2 ? 221 : 34;
    base[y*stride+x]=0xff000000u | gray*0x010101u;
}
