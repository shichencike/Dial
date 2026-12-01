#include <stdint.h>
#include <stddef.h>

/* realworld/ffi_pkt.dial 的 C 桥：
 *  1) C -> Dial：调用 Dial 用 @export 导出的 rw_dial_add / rw_dial_scale。
 *  2) Dial -> C：回报 packed / 自然对齐两套结构体的真实布局。 */

struct __attribute__((packed)) PktHdr { int64_t seq; uint8_t flags; uint8_t len; };
struct RegHdr { int64_t seq; uint8_t flags; uint8_t len; };

extern int64_t rw_dial_add(int64_t a, int64_t b);
extern int64_t rw_dial_scale(int64_t v, int64_t k);

int64_t rw_callback_add(int64_t a, int64_t b)   { return rw_dial_add(a, b); }
int64_t rw_callback_scale(int64_t v, int64_t k) { return rw_dial_scale(v, k); }

int64_t rw_pkt_size(void)       { return (int64_t)sizeof(struct PktHdr); }
int64_t rw_pkt_align(void)      { return (int64_t)_Alignof(struct PktHdr); }
int64_t rw_pkt_off_flags(void)  { return (int64_t)offsetof(struct PktHdr, flags); }
int64_t rw_pkt_off_len(void)    { return (int64_t)offsetof(struct PktHdr, len); }
int64_t rw_reg_size(void)       { return (int64_t)sizeof(struct RegHdr); }
int64_t rw_reg_align(void)      { return (int64_t)_Alignof(struct RegHdr); }
