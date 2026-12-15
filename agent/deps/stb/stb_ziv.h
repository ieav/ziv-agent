// ziv 用 stb 的最小门面（translate-c 的输入）。只暴露解码到 RGB/RGBA 与
// JPEG 编码两个能力；实现见 stb_ziv.c。所有 stb 符号 STATIC，不外泄。
#ifndef ZIV_STB_H
#define ZIV_STB_H
unsigned char* ziv_stbi_load(const unsigned char* data, int len, int* w, int* h, int* channels, int desired_channels);
void ziv_stbi_free(unsigned char* p);
// 把 RGB（comp=3）编码成 JPEG，经 write 回调输出；返回 1 成功。
int ziv_stbi_write_jpg(void* ctx, void (*write)(void* ctx, void* data, int len), int w, int h, int comp, int quality, const unsigned char* data);
#endif
