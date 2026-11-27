#include <stddef.h>
typedef struct FILE FILE;
extern FILE *stderr;
size_t fwrite(const void*, size_t, size_t, FILE*);
int fflush(FILE*);
