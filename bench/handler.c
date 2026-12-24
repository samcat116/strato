// UFFD page server for Firecracker 1.16: on-demand UFFDIO_COPY from an immutable base file.
// usage: handler sock basefile statsfile [die_after_faults]
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <poll.h>
#include <time.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/resource.h>
#include <linux/userfaultfd.h>
struct reg{uint64_t base,size,off;} R[16]; int nr; 
static uint64_t ns(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1000000000ull+t.tv_nsec;}
static uint64_t lat[4000000]; static long nf; static const char*sf; static struct ucred uc;
static int cmp(const void*a,const void*b){uint64_t x=*(uint64_t*)a,y=*(uint64_t*)b;return x<y?-1:x>y;}
static void stats(int s){(void)s;struct rusage u;getrusage(RUSAGE_SELF,&u);FILE*f=fopen(sf,"w");qsort(lat,nf,8,cmp);
 fprintf(f,"{\"faults\":%ld,\"copy_p50_us\":%.2f,\"copy_p99_us\":%.2f,\"cpu_ms\":%.1f,\"peer_pid\":%d,\"peer_uid\":%d}\n",nf,nf?lat[nf/2]/1e3:0,nf?lat[nf*99/100]/1e3:0,
 u.ru_utime.tv_sec*1e3+u.ru_utime.tv_usec/1e3+u.ru_stime.tv_sec*1e3+u.ru_stime.tv_usec/1e3,uc.pid,uc.uid);fclose(f);_exit(0);}
int main(int c,char**v){ sf=v[3]; long die=c>4?atol(v[4]):-1; signal(SIGTERM,stats);
 int bf=open(v[2],O_RDONLY); struct stat st; fstat(bf,&st); char*m=mmap(0,st.st_size,PROT_READ,MAP_PRIVATE,bf,0);
 int l=socket(AF_UNIX,SOCK_STREAM,0); struct sockaddr_un a={.sun_family=AF_UNIX}; strcpy(a.sun_path,v[1]); unlink(v[1]);
 if(bind(l,(void*)&a,sizeof a)||listen(l,1)){perror("bind");return 1;} chmod(v[1],0666); puts("listening"); fflush(stdout);
 int s=accept(l,0,0); socklen_t ul=sizeof uc; getsockopt(s,SOL_SOCKET,SO_PEERCRED,&uc,&ul);
 char buf[8192],cb[CMSG_SPACE(sizeof(int))]; struct iovec io={buf,sizeof buf-1}; struct msghdr h={.msg_iov=&io,.msg_iovlen=1,.msg_control=cb,.msg_controllen=sizeof cb};
 ssize_t n=recvmsg(s,&h,MSG_CMSG_CLOEXEC); buf[n>0?n:0]=0; int u=-1; struct cmsghdr*cm=CMSG_FIRSTHDR(&h); if(cm)memcpy(&u,CMSG_DATA(cm),sizeof u);
 for(char*p=buf;(p=strstr(p,"\"base_host_virt_addr\":"));p++){struct reg*r=&R[nr++];r->base=strtoull(p+22,0,10);r->size=strtoull(strstr(p,"\"size\":")+7,0,10);r->off=strtoull(strstr(p,"\"offset\":")+9,0,10);}
 fprintf(stderr,"handshake peer=%d uid=%d fd=%d %s\n",uc.pid,uc.uid,u,buf);
 struct pollfd pf[2]={{u,POLLIN,0},{s,POLLIN,0}};
 for(;;){ poll(pf,2,-1); if(pf[1].revents&(POLLHUP|POLLIN)){char x;if(recv(s,&x,1,MSG_DONTWAIT)==0)stats(0);}
  struct uffd_msg g[64]; ssize_t k=read(u,g,sizeof g); if(k<=0){if(errno==EAGAIN)continue;stats(0);}
  for(int i=0;i<k/(int)sizeof g[0];i++){ if(g[i].event==UFFD_EVENT_REMOVE){fprintf(stderr,"REMOVE\n");continue;} if(g[i].event!=UFFD_EVENT_PAGEFAULT){fprintf(stderr,"event %d\n",g[i].event);continue;}
   uint64_t t=ns(),ad=g[i].arg.pagefault.address&~4095ull; int j; for(j=0;j<nr;j++)if(ad>=R[j].base&&ad<R[j].base+R[j].size)break; if(j==nr){fprintf(stderr,"bad addr\n");return 3;}
   if(die>=0&&nf>=die){fprintf(stderr,"dying\n");_exit(9);}
   struct uffdio_copy cp={.dst=ad,.src=(uint64_t)(m+R[j].off+ad-R[j].base),.len=4096}; if(ioctl(u,UFFDIO_COPY,&cp)&&errno!=EEXIST)perror("copy"); if(nf<4000000)lat[nf++]=ns()-t; }}
}
