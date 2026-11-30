/* Exercise a symbol supplied by the SDK's compiler runtime. */
extern long long __divdi3(long long, long long);

int main(int argc, char **argv) {
    (void)argv;
    return __divdi3(-30000000007LL, argc + 2) != -10000000002LL;
}
