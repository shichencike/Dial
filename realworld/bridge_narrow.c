#include <stdint.h>

/* realworld/ffi_narrow.dial 的 C 桥：全部用真实 int32_t / float 签名。
 * Dial 侧若把 32 位值按 i64/f64 传递，这里按 4 字节读取即得垃圾。 */

int64_t rw_echo_i32(int32_t v) { return (int64_t)v; }
double  rw_echo_f32(float v)   { return (double)v; }
int32_t rw_ret_i32(int32_t v)  { return v + 1; }
float   rw_ret_f32(float v)    { return v * 2.0f; }

int64_t rw_sum_i32(int32_t a, int32_t b, int32_t c, int32_t d) {
    return (int64_t)((int64_t)a + (int64_t)b + (int64_t)c + (int64_t)d);
}
double rw_sum_f32(float a, float b) { return (double)a + (double)b; }
