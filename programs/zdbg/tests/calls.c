#define _GNU_SOURCE
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/uio.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <time.h>
#include <unistd.h>
#include <sys/wait.h>
#include <sys/eventfd.h>
#include <sys/resource.h>
#include <errno.h>
static void h(int s){(void)s;}
int main(void){
  int p[2]; pipe(p); pipe2(p,O_CLOEXEC|O_NONBLOCK);
  struct pollfd f[2]={{p[0],POLLIN,0},{p[1],POLLOUT|POLLIN,0}}; poll(f,2,0); poll(f,1,10);
  struct iovec v[2]={{"abc",3},{"de\n",3}}; writev(p[1],v,2); char b[100]; struct iovec r[2]={{b,2},{b+2,50}}; readv(p[0],r,2); readv(p[0],r,2);
  int s=socket(AF_INET,SOCK_STREAM|SOCK_CLOEXEC,0); struct sockaddr_in a={.sin_family=AF_INET,.sin_port=htons(80),.sin_addr={htonl(0x7f000001)}};
  connect(s,(void*)&a,sizeof a); a.sin_port=0; bind(s,(void*)&a,sizeof a); listen(s,5); socklen_t n=sizeof a; getsockname(s,(void*)&a,&n);
  int one=1; setsockopt(s,SOL_SOCKET,SO_REUSEADDR,&one,4); n=4; getsockopt(s,SOL_SOCKET,SO_TYPE,&one,&n);
  struct sockaddr_in6 a6={.sin6_family=AF_INET6,.sin6_port=htons(1),.sin6_addr=IN6ADDR_LOOPBACK_INIT}; int s6=socket(AF_INET6,SOCK_DGRAM,0); connect(s6,(void*)&a6,sizeof a6);
  struct sockaddr_un u={.sun_family=AF_UNIX,.sun_path="/nonexistent"}; int su=socket(AF_UNIX,SOCK_STREAM,0); connect(su,(void*)&u,sizeof u); 
  int sp[2]; socketpair(AF_UNIX,SOCK_DGRAM,0,sp); send(sp[0],"hey",3,MSG_NOSIGNAL); recv(sp[1],b,10,MSG_DONTWAIT); recv(sp[1],b,10,MSG_DONTWAIT); sendto(sp[0],"x",1,0,0,0);
  struct msghdr m={.msg_iov=v,.msg_iovlen=2}; sendmsg(sp[0],&m,0); m.msg_iov=r; recvmsg(sp[1],&m,0);
  struct sigaction sa={.sa_handler=h,.sa_flags=SA_RESTART}; sigaddset(&sa.sa_mask,SIGINT); sigaddset(&sa.sa_mask,SIGTERM); sigaction(SIGUSR1,&sa,0); sigaction(SIGUSR1,0,&sa); kill(getpid(),SIGUSR1); raise(SIGUSR1);
  sigset_t ss; sigfillset(&ss); sigprocmask(SIG_BLOCK,&ss,0); sigemptyset(&ss); sigprocmask(SIG_SETMASK,&ss,&ss);
  int e=epoll_create1(EPOLL_CLOEXEC); struct epoll_event ev={.events=EPOLLIN|EPOLLET,.data={.u32=7}}; epoll_ctl(e,EPOLL_CTL_ADD,sp[1],&ev); send(sp[0],"q",1,0); struct epoll_event o[4]; epoll_wait(e,o,4,0); epoll_wait(e,o,4,0);
  struct timespec t={0,1000000}; nanosleep(&t,0); clock_nanosleep(CLOCK_MONOTONIC,0,&t,0); 
  struct stat st; stat("/etc/passwd",&st); stat("/dev/null",&st); fstat(0,&st); stat("/etc",&st); lstat("/bin",&st); stat("/none",&st);
  char l[100]; readlink("/bin",l,100); access("/etc",R_OK|X_OK); access("/q",F_OK); mkdir("/tmp/zz_d",0755); rmdir("/tmp/zz_d"); 
  int d=open("/tmp/zz_f",O_RDWR|O_CREAT|O_TRUNC,0644); write(d,"0123456789abcdef0123456789abcdef0123456789abcdef",48); lseek(d,-4,SEEK_END); read(d,b,10); pread(d,b,40,2); ftruncate(d,5); fchmod(d,0600); fcntl(d,F_GETFL); fcntl(d,F_SETFD,FD_CLOEXEC); fcntl(d,F_DUPFD,50); struct flock fl={.l_type=F_WRLCK,.l_whence=0,.l_start=1,.l_len=2}; fcntl(d,F_SETLK,&fl); dup(d); dup2(d,60); dup3(d,61,O_CLOEXEC); rename("/tmp/zz_f","/tmp/zz_g"); link("/tmp/zz_g","/tmp/zz_h"); symlink("a\tb\"\\x01\x31","/tmp/zz_i"); unlink("/tmp/zz_i"); unlink("/tmp/zz_h"); unlink("/tmp/zz_g"); 
  void*q=mmap(0,8192,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0); madvise(q,4096,MADV_DONTNEED); mprotect(q,4096,PROT_NONE); mmap(0,4096,PROT_READ,MAP_SHARED,99,4096); munmap(q,8192);
  eventfd(3,EFD_NONBLOCK); struct rlimit rl; getrlimit(RLIMIT_NOFILE,&rl); chdir("/tmp"); getcwd(b,100); umask(022); getppid();
  open((char*)1,0); write(1,(void*)8,5); errno=0; syscall(9999,1,2,3,4,5,6);
  if(!fork()){ execl("/bin/echo","echo","a b","c\n",(char*)0); }
  int w; wait(&w); if(!fork()){ kill(getpid(),SIGKILL);} waitpid(-1,&w,0); waitpid(-1,&w,WNOHANG);
  if(!fork()){ *(volatile int*)16=1; } siginfo_t si; waitid(P_ALL,0,&si,WEXITED); pause; 
  return 0; }
