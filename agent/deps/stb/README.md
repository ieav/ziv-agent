# stb（公有领域 / MIT）

ziv 只用两样：`stb_image.h`（解码 PNG / JPEG / GIF / WebP）与 `stb_image_write.h`（编码 JPEG）。
来源 https://github.com/nothings/stb，master 快照取于 2026-12-16（stb_image v2.34、stb_image_write v1.19）。

- `stb_ziv.h` / `stb_ziv.c`：ziv 用的最小门面——`STB_*_IMPLEMENTATION` 只在 .c 里定义一次，
  所有 stb 符号 STATIC；Zig 侧经 translate-c 引入这个头（build.zig），不直接碰 stb 的类型。
- 缩放不走 stb：仓库 master 已没有 resize 头；ziv 只做缩小，`src/util/image_prep.zig` 里
  是一个面积平均（box）降采样，几十行、可单测。
