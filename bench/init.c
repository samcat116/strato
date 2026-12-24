// Guest PID 1: fills a ballast, then obeys one-line commands on ttyS0.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <termios.h>
#include <time.h>
#include <sys/mount.h>
#include <sys/mman.h>
#define MB (1024*1024)
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
int main(void){
  mount("dev","/dev","devtmpfs",0,0);
  int fd=open("/dev/ttyS0",O_RDWR|O_NOCTTY); struct termios t; tcgetattr(fd,&t); cfmakeraw(&t); tcsetattr(fd,TCSANOW,&t);
  dup2(fd,1); setvbuf(stdout,0,_IOLBF,0);
  size_t mb=48; uint64_t*b=mmap(0,mb*MB,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
  madvise(b,mb*MB,MADV_NOHUGEPAGE);
  for(size_t i=0;i<mb*MB/8;i++) b[i]=i*0x9E3779B97F4A7C15ull+1;
  uint64_t want=0; for(size_t i=0;i<mb*MB/8;i+=64) want=want*31+b[i];
  printf("READY %llx\n",(unsigned long long)want);
  char l[128]; int n=0;
  for(;;){ char c; if(read(fd,&c,1)!=1){usleep(20000);continue;} if(c!='\n'&&c!='\r'){if(n<120)l[n++]=c;continue;} l[n]=0;n=0;
    size_t a=0; unsigned long long v=0; double s=now();
    if(sscanf(l,"r %zu",&a)==1){uint64_t h=0;for(size_t i=0;i<a*MB/8;i+=64)h=h*31+b[i];printf("OK r %llx %.1f\n",(unsigned long long)h,now()-s);}
    else if(sscanf(l,"w %zu %llx",&a,&v)==2){for(size_t i=0;i<a*MB/8;i++)b[i]=v;printf("OK w %.1f\n",now()-s);}
    else if(sscanf(l,"f %llx",&v)==1){size_t c2=0;for(size_t i=0;i<mb*MB/8;i++)c2+=b[i]==v;printf("OK f %zu\n",c2);}
    else if(l[0]=='p')printf("OK p\n");
  }}
