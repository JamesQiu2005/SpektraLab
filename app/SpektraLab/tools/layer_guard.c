// layer_guard.c -- a heap guard for Core Animation's layers, inserted into the app by tools/layer_guard_check.sh.
//
// Every `CA::Layer` (what `-[CALayer init]` allocates: 312 bytes, malloc type 0x165299fd on macOS 26-27) is given a page
// of its own, and the page is made unreachable for ever when it is freed. A read or a write of a freed layer then faults
// where it is made, in whatever framework, and the handler prints three stacks: the touch, the free, the allocation. The
// allocator's own check ("memory corruption of free block") speaks only when the block is handed out again, in whoever
// asks next; Address and Thread Sanitizer do not see code that was not built with them, QuartzCore's among it (both were
// clean on the crash this found, 2026-11-14).
//
// The layer's size and type are QuartzCore's and may move with the system: the count printed at the end says whether the
// guard was on them at all, and the script fails a run that guarded too few.
#include <malloc/malloc.h>
#include <sys/mman.h>
#include <signal.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <stdatomic.h>
#include <execinfo.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#define PG 16384ull
#define N (4ull<<20)
#define ST 40
typedef struct { void *a[ST]; void *f[ST]; int na, nf; uint64_t tf, ta; } Rec;
static char *base; static Rec *recs; static atomic_ullong next; static atomic_ullong freed;
typedef unsigned long long tid_t_;
void *malloc_type_zone_malloc(malloc_zone_t *z, size_t s, tid_t_ t);
static struct sigaction oldb, olds;
static int out = 2;
static void say(const char *s){ write(out, s, strlen(s)); }
static void h(int sig, siginfo_t *si, void *u){
  char *p = si->si_addr;
  if (base && p >= base && p < base + N*PG) {
    uint64_t i = (p-base)/PG; char b[300]; Rec *r=&recs[i]; uint64_t me; pthread_threadid_np(NULL,&me);
    snprintf(b,300,"\nlayer-guard: TOUCH AFTER FREE of CA::Layer %llu at +%lld by thread %llu main %d (allocated on %llu, freed on %llu)\n-- the touch\n", i,(long long)((p-base)%PG),me,pthread_main_np(),r->ta,r->tf); say(b);
    void *a[60]; int n=backtrace(a,60); backtrace_symbols_fd(a,n,out);
    say("-- the free\n"); backtrace_symbols_fd(r->f,r->nf,out); say("-- the allocation\n"); backtrace_symbols_fd(r->a,r->na,out); say("layer-guard: end\n");
  }
  sigaction(sig, sig==SIGBUS?&oldb:&olds, NULL);
}
__attribute__((constructor)) static void init(void){
  base = mmap(NULL,N*PG,PROT_NONE,MAP_ANON|MAP_PRIVATE|MAP_NORESERVE,-1,0);
  recs = mmap(NULL,N*sizeof(Rec),PROT_READ|PROT_WRITE,MAP_ANON|MAP_PRIVATE|MAP_NORESERVE,-1,0);
  const char *o=getenv("SPK_LAYER_GUARD_LOG"); if(o){ int f=open(o,O_CREAT|O_WRONLY|O_APPEND,0644); if(f>=0) out=f; }
  if (base==MAP_FAILED||recs==MAP_FAILED){ base=NULL; say("layer-guard: no arena\n"); return; }
  void *w[4]; backtrace(w,4);
  struct sigaction s; memset(&s,0,sizeof s); s.sa_sigaction=h; s.sa_flags=SA_SIGINFO; sigaction(SIGBUS,&s,&oldb); sigaction(SIGSEGV,&s,&olds);
  say("layer-guard: on\n");
}
__attribute__((destructor)) static void fin(void){ char b[100]; snprintf(b,100,"layer-guard: %llu layers guarded, %llu freed\n",(unsigned long long)next,(unsigned long long)freed); say(b); }
static void *my_tzm(malloc_zone_t *z, size_t s, tid_t_ t){
  if (base && s==312 && (t&0xffffffff)==0x165299fd) {
    uint64_t i = atomic_fetch_add(&next,1);
    if (i < N) { char *p=base+i*PG; if (mprotect(p,PG,PROT_READ|PROT_WRITE)==0){ recs[i].na=backtrace(recs[i].a,ST); pthread_threadid_np(NULL,&recs[i].ta); return p; } }
  }
  return malloc_type_zone_malloc(z,s,t);
}
static int mine(void *p){ return base && (char*)p>=base && (char*)p<base+N*PG; }
static void drop(void *p){ uint64_t i=((char*)p-base)/PG; recs[i].nf=backtrace(recs[i].f,ST); pthread_threadid_np(NULL,&recs[i].tf); atomic_fetch_add(&freed,1); madvise(p,PG,MADV_FREE); mprotect(base+i*PG,PG,PROT_NONE); }
static void my_zf(malloc_zone_t *z, void *p){ if(mine(p)) drop(p); else malloc_zone_free(z,p); }
static void my_f(void *p){ if(mine(p)) drop(p); else free(p); }
static size_t my_sz(const void *p){ return mine((void*)p)?320:malloc_size(p); }
#define I(a,b) __attribute__((used,section("__DATA,__interpose"))) static struct{const void*n;const void*o;} i_##b={(void*)a,(void*)b};
I(my_tzm,malloc_type_zone_malloc) I(my_zf,malloc_zone_free) I(my_f,free) I(my_sz,malloc_size)
