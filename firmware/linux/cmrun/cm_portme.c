/* CoreMark port for the cmrun path on soc_linux_npu_top (docs/soc/cmrun.md): CoreMark runs from the 32 KiB local
 * RAM after the cmrun stub copied it there. Derived from the AXI-B1 port (firmware/soc/core_portme.c, T081-final,
 * the 4.2 CoreMark/MHz HDMI build): the timing method is the same (mcycle read in start_time / stop_time, i.e.
 * only the CoreMark workload between them is timed), the workload sources, seeds, ITERATIONS and compiler flags are
 * the same. Differences, all outside the timed window: text goes to the 16550 console (polled) instead of the
 * buffered board UART / HDMI page, the retired count is minstret (this SoC has no bench counter block, so single /
 * dual retire, branch and load counts are unavailable), no NPU run, and a stack high-water line is added. */
#include "coremark.h"
#include <stdarg.h>
#pragma GCC optimize ("Os")
volatile ee_s32 seed1_volatile=0;
volatile ee_s32 seed2_volatile=0;
volatile ee_s32 seed3_volatile=0x66;
volatile ee_s32 seed4_volatile=ITERATIONS;
volatile ee_s32 seed5_volatile=0;
ee_u32 default_num_contexts=1;
static ee_u32 begin_cycle,end_cycle,begin_ret,end_ret;
static unsigned crc_seed,crc_list,crc_matrix,crc_state;
#define UART 0x40002000u
#define STACK_LO 0x80007800u
#define STACK_TOP 0x80007f00u
static int equal(const char *a,const char *b) {while(*a && *a==*b){a++;b++;}return *a==*b;}
static unsigned scaled(unsigned a,unsigned b,unsigned scale) {return b ? (unsigned)(((unsigned long long)a*scale)/b):0;}

static ee_u32 cycle(void) { ee_u32 n;__asm__ volatile("csrr %0,mcycle":"=r"(n));return n; }
static ee_u32 instret(void) { ee_u32 n;__asm__ volatile("csrr %0,minstret":"=r"(n));return n; }
void start_time(void) { begin_cycle=cycle(); begin_ret=instret(); }
void stop_time(void) { end_cycle=cycle(); end_ret=instret(); }
CORE_TICKS get_time(void) { return end_cycle-begin_cycle; }
secs_ret time_in_secs(CORE_TICKS ticks) { return ticks/CPU_CLOCK_HZ; }
void portable_init(core_portable *p,int *argc,char *argv[]) {
  (void)argc;(void)argv;p->portable_id=1;
  ee_printf("V2_BOOT iterations=%u clock_hz=%u port=cmrun-uart\n",(unsigned)ITERATIONS,CPU_CLOCK_HZ);
}
__attribute__((optimize("Os"))) void portable_fini(core_portable *p) {
  p->portable_id=0;
  unsigned clock_ticks=get_time(),ticks=clock_ticks,instructions=end_ret-begin_ret;
  unsigned good=crc_seed==0xe9f5 && crc_list==0xe714 && crc_matrix==0x1fd7 && crc_state==0x8e3a;
  unsigned qualified=good && clock_ticks>=CPU_CLOCK_HZ*10u;
  unsigned cm=(unsigned)(((unsigned long long)ITERATIONS*1000000000000ull)/(ticks?ticks:1));
  unsigned cps=(unsigned)(((unsigned long long)ITERATIONS*CPU_CLOCK_HZ*1000ull)/(ticks?ticks:1));
  unsigned ipc=scaled(instructions,ticks,1000000),cpi=scaled(ticks,instructions,1000000);
  unsigned low=STACK_TOP;                         /* lowest stack word the run changed (painted by cm_start.S) */
  for(unsigned a=STACK_LO;a<STACK_TOP;a+=4) if(*(volatile unsigned *)a!=0x5ca1ab1eu) {low=a;break;}
  ee_printf("CMRUN_COUNTS cycles=%u retired=%u clock_cycles=%u\n",ticks,instructions,clock_ticks);
  ee_printf("CMRUN_METRICS cm_mhz_u6=%u cm_s_u3=%u ipc_u6=%u cpi_u6=%u elapsed_ms=%u\n",cm,cps,ipc,cpi,ticks/100000u);
  ee_printf("CMRUN_CRC crc_ok=%u formal_duration=%u\n",good,qualified);
  ee_printf("CMRUN_STACK used=%u margin=%u\n",STACK_TOP-low,low-STACK_LO);
  ee_printf("CMRUN_END status=%s\n",qualified?"MEASURED_VALID":(good?"CALIBRATION_ONLY":"CRC_FAIL"));
}
static void putc_uart(char c) {
  while(!(*(volatile unsigned *)(UART+20)&0x20)) {}
  *(volatile unsigned *)UART=(unsigned char)c;
}
static int number(unsigned n,unsigned base,unsigned width,int pad,char sign) {
  char buffer[32];unsigned used=0;int count=0;
  do { unsigned digit=n%base;buffer[used++]=(char)(digit<10 ? '0'+digit:'a'+digit-10);n/=base; } while(n);
  if(sign) {putc_uart(sign);count++;}
  while(width>used) {putc_uart((char)pad);width--;count++;}
  while(used) {putc_uart(buffer[--used]);count++;}
  return count;
}
int ee_printf(const char *fmt,...) {
  va_list ap;va_start(ap,fmt);int count=0;
  {
    va_list cp;va_copy(cp,ap);
    if(equal(fmt,"seedcrc          : 0x%04x\n")) crc_seed=va_arg(cp,unsigned);
    else if(equal(fmt,"[%d]crclist       : 0x%04x\n")) {(void)va_arg(cp,int);crc_list=va_arg(cp,unsigned);}
    else if(equal(fmt,"[%d]crcmatrix     : 0x%04x\n")) {(void)va_arg(cp,int);crc_matrix=va_arg(cp,unsigned);}
    else if(equal(fmt,"[%d]crcstate      : 0x%04x\n")) {(void)va_arg(cp,int);crc_state=va_arg(cp,unsigned);}
    va_end(cp);
  }
  while(*fmt) {
    if(*fmt!='%') {putc_uart(*fmt++);count++;continue;}
    fmt++;unsigned width=0;int pad=' ';if(*fmt=='0') {pad='0';fmt++;}
    while(*fmt>='0'&&*fmt<='9') {width=width*10+(unsigned)(*fmt++-'0');}
    if(*fmt=='l') fmt++;
    char spec=*fmt++;
    if(spec=='s') {const char *s=va_arg(ap,const char *);while(*s){putc_uart(*s++);count++;}}
    else if(spec=='d') {int n=va_arg(ap,int);count+=number(n<0 ? 0u-(unsigned)n:(unsigned)n,10,width,pad,n<0 ? '-':0);}
    else if(spec=='u'||spec=='x') count+=number(va_arg(ap,unsigned),spec=='x' ? 16:10,width,pad,0);
    else if(spec=='c') {putc_uart((char)va_arg(ap,int));count++;}
    else if(spec=='%') {putc_uart('%');count++;}
    else {putc_uart('?');count++;}
  }
  va_end(ap);return count;
}
void *memset(void *p,int c,size_t n) {unsigned char *d=p;while(n--)*d++=(unsigned char)c;return p;}
void *memcpy(void *p,const void *q,size_t n) {unsigned char *d=p;const unsigned char *s=q;while(n--)*d++=*s++;return p;}
