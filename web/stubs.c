/* thread-affinity calls that the Verilator run time references but a single-threaded page never makes */
int pthread_getaffinity_np(void *t, unsigned long n, void *s) { (void)t; (void)n; (void)s; return 1; }
int pthread_setaffinity_np(void *t, unsigned long n, const void *s) { (void)t; (void)n; (void)s; return 1; }
int sched_getcpu(void) { return 0; }
