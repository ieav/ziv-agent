// stb 单头文件的实现集中在这里（STB_*_IMPLEMENTATION 只在一处定义）。
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#define STBI_NO_PSD
#define STBI_NO_TGA
#define STBI_NO_HDR
#define STBI_NO_PIC
#define STBI_NO_PNM
#define STBI_NO_LINEAR
#include "stb_image.h"

#define STB_IMAGE_WRITE_STATIC
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

#include "stb_ziv.h"

unsigned char* ziv_stbi_load(const unsigned char* data, int len, int* w, int* h, int* channels, int desired_channels) {
    return stbi_load_from_memory(data, len, w, h, channels, desired_channels);
}
void ziv_stbi_free(unsigned char* p) { stbi_image_free(p); }

typedef struct { void* ctx; void (*write)(void*, void*, int); } ziv_wctx;
static void ziv_write_cb(void* ctx, void* data, int len) {
    ziv_wctx* w = (ziv_wctx*)ctx;
    w->write(w->ctx, data, len);
}
int ziv_stbi_write_jpg(void* ctx, void (*write)(void*, void*, int), int w, int h, int comp, int quality, const unsigned char* data) {
    ziv_wctx wc = { ctx, write };
    return stbi_write_jpg_to_func(ziv_write_cb, &wc, w, h, comp, data, quality);
}
