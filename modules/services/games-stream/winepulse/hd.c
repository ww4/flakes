/* Included by winepulse's pulse.c: plays better copies of a game's recorded sounds.
 *
 * KIDS_HD names a folder with pairs <name>.src (the game's own 8-bit mono samples,
 * without a header) and <name>.hd (the same sounds, 44.1 kHz 16-bit at half level,
 * exactly 44100/rate samples for each one in .src; or <name>.hd2, the same in stereo). When the game plays 8-bit mono
 * sound, each block is looked up in the .src files, and the matching piece of the .hd
 * file goes to PulseAudio instead.
 *
 * Some games add several sounds together themselves. The sounds being played ("voices")
 * are followed; what the game sent minus those is looked up as well, and if it is in the
 * files too, it is one more voice. Whatever is left over is played as it is, on top of
 * the better copies. All of it takes exactly the same time as the original. */
#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define HD_RATE 44100
#define HD_WIN 32                     /* bytes compared by hash */
#define HD_FILES 128

struct hd_file { const BYTE *src; const short *hd; UINT32 len; UINT32 ratio; UINT32 ch; };
#define HD_VOICES 4
struct hd_voice { int file; UINT32 pos; };
struct hd_state { UINT32 ratio, bytes; int count; struct hd_voice v[HD_VOICES]; float last[2], prev, step[2]; int bias; UINT64 hits, misses; };

static struct hd_file hd_files[HD_FILES];
static int hd_count = -1, hd_channels = 1;
static UINT32 *hd_table, hd_mask;     /* file << 26 | (offset / HD_WIN) + 1, 0 = empty */
static FILE *hd_log;

static UINT32 hd_hash(const BYTE *p)
{
    UINT64 h = 0, v; int i;
    for (i = 0; i < HD_WIN; i += 8) { memcpy(&v, p + i, 8); h = (h ^ v) * 0x9e3779b97f4a7c15ull; h ^= h >> 29; }
    return h ^ (h >> 32);
}

/* Quiet or constant stretches are everywhere: useless for finding a place. */
static BOOL hd_distinct(const BYTE *p)
{
    int i, lo = 255, hi = 0;
    for (i = 0; i < HD_WIN; i++) { if (p[i] < lo) lo = p[i]; if (p[i] > hi) hi = p[i]; }
    return hi - lo >= 6;
}

static const void *hd_map(const char *path, off_t *size)
{
    struct stat st; void *p; int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    if (fstat(fd, &st) || !st.st_size) { close(fd); return NULL; }
    p = mmap(NULL, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    *size = st.st_size;
    return p == MAP_FAILED ? NULL : p;
}

static void hd_load(void)
{
    const char *dir = getenv("KIDS_HD"), *log = getenv("KIDS_HD_LOG");
    char path[1024]; struct dirent *e; DIR *d; UINT64 total = 0; UINT32 i, slot; int f;

    hd_count = 0;
    if (!dir || !(d = opendir(dir))) return;
    if (log) hd_log = fopen(log, "a");
    while ((e = readdir(d)) && hd_count < HD_FILES)
    {
        struct hd_file *h = &hd_files[hd_count]; off_t a, b; size_t n = strlen(e->d_name);
        if (n < 5 || strcmp(e->d_name + n - 4, ".src")) continue;
        snprintf(path, sizeof(path), "%s/%s", dir, e->d_name);
        if (!(h->src = hd_map(path, &a))) continue;
        strcpy(path + strlen(path) - 4, ".hd");
        strcat(path, "2");
        h->ch = 2;
        if (!(h->hd = hd_map(path, &b))) { h->ch = 1; path[strlen(path) - 1] = 0; if (!(h->hd = hd_map(path, &b))) continue; }
        b /= h->ch;
        if (b % (a * 2) || (b / (a * 2) != 2 && b / (a * 2) != 4) || a >> 30) continue;   /* wrong length */
        hd_channels = max(hd_channels, (int)h->ch);
        h->len = a; h->ratio = b / (a * 2); total += a / HD_WIN; hd_count++;
    }
    closedir(d);
    if (!hd_count) return;
    for (hd_mask = 1024; hd_mask < total * 2; hd_mask *= 2) ;
    if (!(hd_table = calloc(hd_mask--, sizeof(*hd_table)))) { hd_count = 0; return; }
    for (f = 0; f < hd_count; f++)
        for (i = 0; i + HD_WIN <= hd_files[f].len; i += HD_WIN)
        {
            const BYTE *p = hd_files[f].src + i; int tries = 0;
            if (!hd_distinct(p)) continue;
            for (slot = hd_hash(p) & hd_mask; hd_table[slot] && tries < 24; slot = (slot + 1) & hd_mask) tries++;
            if (!hd_table[slot]) hd_table[slot] = (UINT32)f << 25 | (i / HD_WIN + 1);
        }
    if (hd_log) { fprintf(hd_log, "%d files, %llu places\n", hd_count, (unsigned long long)total); fflush(hd_log); }
}

/* Output samples per input sample for this kind of stream, 0 = leave it alone. */
static UINT32 hd_ratio(const pa_sample_spec *ss)
{
    int f;
    if (hd_count < 0) hd_load();
    if (ss->format != PA_SAMPLE_U8 || ss->channels != 1 || HD_RATE % ss->rate) return 0;
    for (f = 0; f < hd_count; f++) if (hd_files[f].ratio == HD_RATE / ss->rate) return hd_files[f].ratio;
    return 0;
}

/* How much of buf[0..n) is at this place in the file. */
static UINT32 hd_same(const struct hd_file *h, UINT32 pos, const BYTE *buf, UINT32 n)
{
    UINT32 i = 0;
    if (pos >= h->len) return 0;
    n = min(n, h->len - pos);
    while (i < n && h->src[pos + i] == buf[i]) i++;
    return i;
}

/* The place in the files that buf[0..n) comes from. */
static BOOL hd_find(UINT32 ratio, struct hd_voice *v, const BYTE *buf, UINT32 n)
{
    UINT32 i, slot, best = 0; int tries;
    for (i = 0; i + HD_WIN <= n; i++)
    {
        if (!hd_distinct(buf + i)) continue;
        for (tries = 0, slot = hd_hash(buf + i) & hd_mask; hd_table[slot] && tries < 24; slot = (slot + 1) & hd_mask, tries++)
        {
            int f = hd_table[slot] >> 25; UINT32 at = ((hd_table[slot] & 0x1ffffff) - 1) * HD_WIN, same;
            if (hd_files[f].ratio != ratio || at < i || memcmp(hd_files[f].src + at, buf + i, HD_WIN)) continue;
            same = hd_same(&hd_files[f], at - i, buf, n);   /* must hold from the start of the block */
            if (same > best) { best = same; v->file = f; v->pos = at - i; }
        }
        if (best == n) return TRUE;
        if (best) break;
    }
    if (best < HD_WIN) return FALSE;
    return TRUE;
}

static void hd_read_ahead(const struct hd_voice *v)
{
    const struct hd_file *h = &hd_files[v->file];
    size_t from = (size_t)v->pos * h->ratio * h->ch * 2 & ~(size_t)4095, end = (size_t)h->len * h->ratio * h->ch * 2;
    madvise((char *)h->hd + from, min((size_t)1 << 20, end - from), MADV_WILLNEED);
}

/* Games that add sounds together can be off by one for each (127 taken for the middle),
 * so "just these voices" allows a constant difference of 0 to HD_VOICES - 1: the bias. */

/* What the voices in the set add up to at offset i, as the game would have sent it. */
static int hd_sum(const struct hd_state *s, UINT32 set, UINT32 i)
{
    int k, sum = 0;
    for (k = 0; k < s->count; k++)
        if (set >> k & 1 && s->v[k].pos + i < hd_files[s->v[k].file].len) sum += hd_files[s->v[k].file].src[s->v[k].pos + i] - 128;
    return sum;
}

/* Is buf[0..) just these voices? Returns for how long. */
static UINT32 hd_known(const struct hd_state *s, UINT32 set, const BYTE *buf, UINT32 n, int *bias)
{
    int b = buf[0] - 128 - hd_sum(s, set, 0);
    UINT32 i;
    if (b < 0 || b >= HD_VOICES) b = *bias;
    *bias = b;
    for (i = 0; i < n; i++)
    {
        int v = hd_sum(s, set, i) + 128 + b;
        if (buf[i] != (v < 0 ? 0 : v > 255 ? 255 : v)) break;
    }
    return i;
}

/* buf minus the voices in the set; returns its energy. */
static UINT64 hd_rest(const struct hd_state *s, UINT32 set, const BYTE *buf, UINT32 n, int bias, BYTE *rest)
{
    UINT64 e = 0; UINT32 i;
    for (i = 0; i < n; i++)
    {
        int v = buf[i] - bias - hd_sum(s, set, i);
        rest[i] = v < 0 ? 0 : v > 255 ? 255 : v;
        e += (rest[i] - 128) * (rest[i] - 128);
    }
    return e;
}

static void hd_keep(struct hd_state *s, UINT32 set)
{
    int k, n = 0;
    for (k = 0; k < s->count; k++) if (set >> k & 1) s->v[n++] = s->v[k];
    s->count = n;
}

/* n input bytes to n * ratio * hd_channels floats. */
static void hd_convert(struct hd_state *s, const BYTE *buf, UINT32 n, float *out)
{
    UINT64 before = s->hits + s->misses;

    while (n)
    {
        BYTE rest[512];
        UINT32 all = (1u << s->count) - 1, take = min(n, (UINT32)sizeof(rest)), same, i, j;
        BOOL changed = FALSE;
        int k, b, t, bias = s->bias;

        same = hd_known(s, all, buf, take, &bias);
        if (same) { take = same; s->bias = bias; memset(rest, 0x80, take); }
        else
        {
            /* Something started or stopped. In order: a new sound on top of the others,
             * one of them stopped (and maybe another started), all of them stopped. */
            UINT32 sets[HD_VOICES + 2], best = all; int c = 0;
            UINT64 e, least;
            struct hd_voice v;

            sets[c++] = all;
            if (s->count > 1) for (k = 0; k < s->count; k++) sets[c++] = all & ~(1u << k);
            if (s->count) sets[c++] = 0;
            for (k = 0; k < c; k++)
            {
                int playing = __builtin_popcount(sets[k]);
                if (k && hd_known(s, sets[k], buf, take, &bias) == take) { hd_keep(s, sets[k]); changed = TRUE; break; }
                if (playing == HD_VOICES) continue;
                for (t = 0; t < HD_VOICES && !changed; t++)
                {
                    b = (playing + t) % HD_VOICES;           /* the likely one first */
                    hd_rest(s, sets[k], buf, take, b, rest);
                    if (!hd_find(s->ratio, &v, rest, take)) continue;
                    hd_keep(s, sets[k]); s->v[s->count++] = v; bias = b; hd_read_ahead(&v); changed = TRUE;
                }
                if (changed) break;
            }
            if (changed) s->bias = bias;
            if (changed && hd_known(s, (1u << s->count) - 1, buf, take, &bias)) { s->step[0] = s->step[1] = 1e9f; continue; }
            /* Not in the files: play the rest as it is. Drop voices that only make it louder. */
            all = (1u << s->count) - 1;
            least = hd_rest(s, all, buf, take, s->bias, rest);
            for (best = all, k = 1; k < c && !changed; k++)
                if ((e = hd_rest(s, sets[k], buf, take, s->bias, rest)) * 2 < least) { least = e; best = sets[k]; }
            if (best != all) { hd_keep(s, best); s->step[0] = s->step[1] = 1e9f; }
            hd_rest(s, (1u << s->count) - 1, buf, take, s->bias, rest);
        }

        for (i = 0; i < take; i++)
        {
            float v = (rest[i] - 128) / 128.0f;
            for (j = 0; j < s->ratio; j++)
            {
                float raw = s->prev + (v - s->prev) * (j + 1) / s->ratio, y;
                int c;
                for (c = 0; c < hd_channels; c++)
                {
                    for (y = raw, k = 0; k < s->count; k++)
                    {
                        const struct hd_file *h = &hd_files[s->v[k].file];
                        if (s->v[k].pos + i < h->len)
                            y += h->hd[((size_t)(s->v[k].pos + i) * s->ratio + j) * h->ch + (h->ch == 2 ? c : 0)] / 16384.0f;
                    }
                    if (s->step[c] == 1e9f) s->step[c] = s->last[c] - y;    /* no click where two sources meet */
                    s->last[c] = *out++ = y + s->step[c];
                    s->step[c] *= 0.985f;
                }
            }
            s->prev = v;
        }
        for (i = 0, j = 0; i < take; i++) j += rest[i] != 0x80;
        s->misses += j; s->hits += take - j;
        /* Move on, and forget voices that have ended: nothing more for 0.1 s. */
        for (k = 0, all = 0; k < s->count; k++)
        {
            const struct hd_file *h = &hd_files[s->v[k].file];
            s->v[k].pos += take;
            for (i = 0; i < 2048 && s->v[k].pos + i < h->len && h->src[s->v[k].pos + i] == 0x80; i++) ;
            if (i < 2048 && s->v[k].pos + i < h->len) all |= 1u << k;
        }
        hd_keep(s, all);
        buf += take; n -= take;
    }
    /* Some games keep one stream open all the time: a line every 10 seconds. */
    if (hd_log && before / 220500 != (s->hits + s->misses) / 220500)
    {
        fprintf(hd_log, "stream %p: %llu samples swapped, %llu as they were so far\n", (void *)s,
                (unsigned long long)s->hits, (unsigned long long)s->misses);
        fflush(hd_log);
    }
}
