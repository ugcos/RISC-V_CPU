/* V2 bare-metal platform port; benchmark algorithms/framework are unmodified.
 * Output uses a simulation-only RAM mailbox, not a fabricated UART interface.
 * One iteration is CRC calibration only; original >=10-second check remains.
 */
#include "coremark.h"
#include <stdarg.h>
volatile ee_s32 seed1_volatile=0;
volatile ee_s32 seed2_volatile=0;
volatile ee_s32 seed3_volatile=0x66;
volatile ee_s32 seed4_volatile=ITERATIONS;
volatile ee_s32 seed5_volatile=0;
ee_u32 default_num_contexts=1;
static ee_u32 begin_cycle,end_cycle;
static ee_u32 cycle(void) { ee_u32 n;__asm__ volatile("csrr %0,mcycle":"=r"(n));return n; }
void start_time(void) { begin_cycle=cycle(); }
void stop_time(void) { end_cycle=cycle(); }
CORE_TICKS get_time(void) { return end_cycle-begin_cycle; }
secs_ret time_in_secs(CORE_TICKS ticks) { return ticks/CPU_CLOCK_HZ; }
void portable_init(core_portable *p,int *argc,char *argv[]) {
  (void)argc;(void)argv;p->portable_id=1;
#ifdef V2_UART_DIAGNOSTICS
  /* Before the official benchmark start_time; never an in-window progress IO. */
  ee_printf("V2_BOOT iterations=%u clock_hz=%u diag=1\n",(unsigned)ITERATIONS,CPU_CLOCK_HZ);
#endif
}
void portable_fini(core_portable *p) {
  p->portable_id=0;
  ee_printf("V2 calibration cycles=%u iterations=%u clock_hz=%u\n",get_time(),(unsigned)ITERATIONS,CPU_CLOCK_HZ);
  *(volatile unsigned *)0x80007ff0=1;
}
static void putc_mmio(char c) { *(volatile unsigned char *)0x80007fe0=(unsigned char)c; }
static int number(unsigned n,unsigned base,unsigned width,int pad,char sign) {
  char buffer[32];unsigned used=0;int count=0;
  do { unsigned digit=n%base;buffer[used++]=(char)(digit<10 ? '0'+digit:'a'+digit-10);n/=base; } while(n);
  if(sign) {putc_mmio(sign);count++;}
  while(width>used) {putc_mmio((char)pad);width--;count++;}
  while(used) {putc_mmio(buffer[--used]);count++;}
  return count;
}
int ee_printf(const char *fmt,...) {
  va_list ap;va_start(ap,fmt);int count=0;
  while(*fmt) {
    if(*fmt!='%') {putc_mmio(*fmt++);count++;continue;}
    fmt++;unsigned width=0;int pad=' ';if(*fmt=='0') {pad='0';fmt++;}
    while(*fmt>='0'&&*fmt<='9') {width=width*10+(unsigned)(*fmt++-'0');}
    if(*fmt=='l') fmt++; // RV32 long and int have the same width.
    char spec=*fmt++;
    if(spec=='s') {const char *s=va_arg(ap,const char *);while(*s){putc_mmio(*s++);count++;}}
    else if(spec=='d') {int n=va_arg(ap,int);count+=number(n<0 ? 0u-(unsigned)n:(unsigned)n,10,width,pad,n<0 ? '-':0);}
    else if(spec=='u'||spec=='x') count+=number(va_arg(ap,unsigned),spec=='x' ? 16:10,width,pad,0);
    else if(spec=='c') {putc_mmio((char)va_arg(ap,int));count++;}
    else if(spec=='%') {putc_mmio('%');count++;}
    else {putc_mmio('?');count++;}
  }
  va_end(ap);return count;
}
void *memset(void *p,int c,size_t n) {unsigned char *d=p;while(n--)*d++=(unsigned char)c;return p;}
void *memcpy(void *p,const void *q,size_t n) {unsigned char *d=p;const unsigned char *s=q;while(n--)*d++=*s++;return p;}
