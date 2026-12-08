#ifndef CORE_PORTME_H
#define CORE_PORTME_H
#include <stddef.h>
#include <stdint.h>
#define HAS_FLOAT 0
#define HAS_TIME_H 0
#define USE_CLOCK 0
#define HAS_STDIO 0
#define HAS_PRINTF 0
#define COMPILER_VERSION "GCC " __VERSION__
#ifdef V2_COMPILER_FLAGS
#define COMPILER_FLAGS V2_COMPILER_FLAGS
#else
#define COMPILER_FLAGS "-O3 -march=rv32im_zicsr_zifencei -mabi=ilp32 -fno-builtin -fno-common -ffunction-sections -fdata-sections"
#endif
#define MEM_LOCATION "STATIC shared executable RAM"
#define SEED_METHOD SEED_VOLATILE
#define MEM_METHOD MEM_STATIC
#define MULTITHREAD 1
#define MAIN_HAS_NOARGC 1
#define MAIN_HAS_NORETURN 0
#define CORE_DEBUG 0
#ifndef ITERATIONS
#define ITERATIONS 1
#endif
#define CPU_CLOCK_HZ 100000000u
typedef int16_t ee_s16;
typedef uint16_t ee_u16;
typedef int32_t ee_s32;
typedef uint32_t ee_u32;
typedef uint8_t ee_u8;
typedef double ee_f32;
typedef uintptr_t ee_ptr_int;
typedef size_t ee_size_t;
typedef uint32_t CORE_TICKS;
#define CORETIMETYPE ee_u32
#define align_mem(x) (void *)(4 + (((ee_ptr_int)(x)-1)&~(ee_ptr_int)3))
typedef struct { ee_u8 portable_id; } core_portable;
extern ee_u32 default_num_contexts;
void portable_init(core_portable *p,int *argc,char *argv[]);
void portable_fini(core_portable *p);
int ee_printf(const char *fmt,...);
#endif
