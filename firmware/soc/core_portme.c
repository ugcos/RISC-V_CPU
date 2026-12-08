/* AXI-B1 SoC variant of firmware/interactive/core_portme.c (T081-final): identical except that
 * portable_fini, after stop_time and before the character page, calls soc_npu_run() (soc_npu.c) and
 * prints its result on the console and on page rows 26..31. SOC_SIM_TOHOST (simulation images only)
 * writes tohost 0x80007ff0 = 1 pass / 3 fail just before the result commit.
 * Original header follows.
 * T068 board port: fixed official CoreMark algorithms are unchanged.
 * UART text is buffered in independent MMIO storage, then serialized after
 * result commit. The write-only OSD page is prepared only after stop_time.
 * Short iterations are CRC calibration, never a formal >=10-second score.
 */
#include "coremark.h"
#include <stdarg.h>
/* Board presentation/formatting only; vendor workload retains unroll_inline. */
#pragma GCC optimize ("Os")
volatile ee_s32 seed1_volatile=0;
volatile ee_s32 seed2_volatile=0;
volatile ee_s32 seed3_volatile=0x66;
volatile ee_s32 seed4_volatile=ITERATIONS;
volatile ee_s32 seed5_volatile=0;
ee_u32 default_num_contexts=1;
static ee_u32 begin_cycle,end_cycle;
#define BOARD ((volatile unsigned *)0x40000000u)
static unsigned crc_seed,crc_list,crc_matrix,crc_state;
static unsigned page_output,page_cursor;
static int equal(const char *a,const char *b) {while(*a && *a==*b){a++;b++;}return *a==*b;}
static void page_at(unsigned row) {page_cursor=row*64;page_output=1;}
static unsigned scaled(unsigned a,unsigned b,unsigned scale) {return b ? (unsigned)(((unsigned long long)a*scale)/b):0;}
void soc_npu_run(void);
void soc_npu_report(void (*row)(unsigned));
extern unsigned soc_ok,soc_cycles,soc_err,soc_first,soc_stop,soc_sum[9];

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
__attribute__((optimize("Os"))) void portable_fini(core_portable *p) {
  p->portable_id=0;
  unsigned ticks=get_time(),instructions=BOARD[1],single=BOARD[2],dual=BOARD[3];
  unsigned branches=BOARD[4],loads=BOARD[5];
  unsigned good=crc_seed==0xe9f5 && crc_list==0xe714 && crc_matrix==0x1fd7 && crc_state==0x8e3a;
  unsigned qualified=good && ticks>=CPU_CLOCK_HZ*10u;
  unsigned cm=(unsigned)(((unsigned long long)ITERATIONS*1000000000000ull)/(ticks?ticks:1));
  unsigned cps=(unsigned)(((unsigned long long)ITERATIONS*CPU_CLOCK_HZ*1000ull)/(ticks?ticks:1));
  unsigned ipc=scaled(instructions,ticks,1000000),cpi=scaled(ticks,instructions,1000000);
  BOARD[9]=ticks;BOARD[10]=(crc_list<<16)|crc_seed;BOARD[11]=(crc_state<<16)|crc_matrix;
  BOARD[12]=ITERATIONS;BOARD[13]=good|(qualified<<1);
  ee_printf("T068_BEGIN version=BH100-RC board=PG2L100H clock_hz=%u iterations=%u\n",CPU_CLOCK_HZ,(unsigned)ITERATIONS);
  ee_printf("T068_COUNTS cycles=%u retired=%u single_retire=%u dual_retire=%u branches=%u loads=%u\n",ticks,instructions,single,dual,branches,loads);
  ee_printf("T068_METRICS cm_mhz_u6=%u cm_s_u3=%u ipc_u6=%u cpi_u6=%u elapsed_ms=%u\n",cm,cps,ipc,cpi,ticks/100000u);
  ee_printf("T068_CRC seed=%04x list=%04x matrix=%04x state=%04x crc_ok=%u formal_duration=%u\n",crc_seed,crc_list,crc_matrix,crc_state,good,qualified);
  ee_printf("T068_NA issue predictor redirect waits pds\n");
  ee_printf("T068_END status=%s\n",qualified?"MEASURED_VALID":(good?"CALIBRATION_ONLY":"CRC_FAIL"));
  soc_npu_run();          /* after stop_time and the window counters, before the character page */
  ee_printf("SOC_NPU first=%u stop=%u cycles=%u err=%x ok=%u fnv=%x/%x/%x\n",soc_first,soc_stop,soc_cycles,soc_err,soc_ok,
            soc_sum[6],soc_sum[7],soc_sum[8]);
  for(unsigned i=0;i<2048;i++) *(volatile unsigned char *)(0x40001000u+i)=' ';
  page_at(1);ee_printf("ZIGUANG RISC V | CPU BENCHMARK DASHBOARD");
  page_at(3);ee_printf("BH100 RC  PG2L100H  100 MHZ");
  page_at(5);ee_printf("COREMARK / MHZ");page_at(6);ee_printf("%u.%06u",cm/1000000,cm%1000000);
  page_at(9);ee_printf("COREMARK/S %u.%03u   ELAPSED %u MS",cps/1000,cps%1000,ticks/100000u);
  page_at(11);ee_printf("IPC %u.%06u   CPI %u.%06u",ipc/1000000,ipc%1000000,cpi/1000000,cpi%1000000);
  page_at(13);ee_printf("CYCLES %u    RETIRED %u",ticks,instructions);
  page_at(15);ee_printf("SINGLE RET %u  DUAL RET %u",single,dual);
  page_at(17);ee_printf("ISSUE RATE N/A   BRANCH ACCURACY N/A   MPKI N/A");
  page_at(19);ee_printf("BRANCH %u LOAD %u ITER %u",branches,loads,(unsigned)ITERATIONS);
  page_at(21);ee_printf("CRC %04x %04x %04x %04x  %s",crc_seed,crc_list,crc_matrix,crc_state,good?"CRC OK":"FAIL");
  page_at(23);ee_printf("%s",qualified?"MEASURED VALID - BOARD PENDING":"CALIBRATION ONLY");
  page_at(25);ee_printf("AXI-B1 SOC  CPU T081-FINAL  NPU V5_LEAN");
  soc_npu_report(page_at);
  page_output=0;
#ifdef SOC_SIM_TOHOST
  __asm__ volatile("fence":::"memory");
  *(volatile unsigned *)0x80007ff0u=(soc_ok && good) ? 1u:3u;
#endif
  BOARD[6]=0xc0680001u;
}
static void putc_mmio(char c) {
  if(page_output) {if(page_cursor<2048) *(volatile unsigned char *)(0x40001000u+page_cursor++)=(unsigned char)c;}
  else *(volatile unsigned char *)0x80007fe0=(unsigned char)c;
}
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
  if(!page_output) {
    va_list cp;va_copy(cp,ap);
    if(equal(fmt,"seedcrc          : 0x%04x\n")) crc_seed=va_arg(cp,unsigned);
    else if(equal(fmt,"[%d]crclist       : 0x%04x\n")) {(void)va_arg(cp,int);crc_list=va_arg(cp,unsigned);}
    else if(equal(fmt,"[%d]crcmatrix     : 0x%04x\n")) {(void)va_arg(cp,int);crc_matrix=va_arg(cp,unsigned);}
    else if(equal(fmt,"[%d]crcstate      : 0x%04x\n")) {(void)va_arg(cp,int);crc_state=va_arg(cp,unsigned);}
    va_end(cp);
  }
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
