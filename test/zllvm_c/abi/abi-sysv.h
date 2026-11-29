struct pair { int x, y; };
struct mixed { long i; double f; };
struct big { long a, b, c; };
struct pair gp(struct pair);
struct mixed both(struct mixed);
struct big stack(struct big, long);
long exhausted(long,long,long,long,long,long,struct mixed);
double collect(int, ...);
int check(void);
