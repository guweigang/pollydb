#ifndef POLLY_CHUNK_INDEX_STAT_H
#define POLLY_CHUNK_INDEX_STAT_H

#include <stdint.h>
#include <sys/stat.h>

typedef struct {
    uint64_t device;
    uint64_t inode;
    uint64_t size;
    int64_t mtime_sec;
    int64_t mtime_nsec;
    int64_t ctime_sec;
    int64_t ctime_nsec;
} polly_chunk_index_stat;

static inline int polly_read_chunk_index_stat(int fd, polly_chunk_index_stat *out) {
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0) {
        return -1;
    }
    out->device = st.st_dev;
    out->inode = st.st_ino;
    out->size = st.st_size;
#ifdef __APPLE__
    out->mtime_sec = st.st_mtimespec.tv_sec;
    out->mtime_nsec = st.st_mtimespec.tv_nsec;
    out->ctime_sec = st.st_ctimespec.tv_sec;
    out->ctime_nsec = st.st_ctimespec.tv_nsec;
#else
    out->mtime_sec = st.st_mtim.tv_sec;
    out->mtime_nsec = st.st_mtim.tv_nsec;
    out->ctime_sec = st.st_ctim.tv_sec;
    out->ctime_nsec = st.st_ctim.tv_nsec;
#endif
    return 0;
}

#endif
