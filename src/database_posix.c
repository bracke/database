#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>

#ifdef _WIN32
#include <io.h>
#include <windows.h>
#else
#include <sys/file.h>
#include <unistd.h>
#endif

#ifndef O_DIRECTORY
#define O_DIRECTORY 0
#endif

/* The descriptors these return are used only to sync and to lock. */

int database_posix_open_file(const char *path, int read_only, int create)
{
    int flags = read_only ? O_RDONLY : O_RDWR;

#ifdef _WIN32
    flags |= O_BINARY;
#endif
    if (create) {
        return open(path, flags | O_CREAT, 0666);
    }
    return open(path, flags);
}

#ifdef _WIN32

/* Windows has no descriptor for a directory and keeps an entry once its
   file is flushed: the null device stands in, and syncing it does nothing. */
int database_posix_open_directory(const char *path)
{
    (void)path;
    return open("NUL", O_RDONLY);
}

int database_posix_fsync(int fd)
{
    HANDLE handle = (HANDLE)_get_osfhandle(fd);

    if (handle == INVALID_HANDLE_VALUE) {
        return -1;
    }
    if (GetFileType(handle) != FILE_TYPE_DISK) {
        return 0;
    }
    return FlushFileBuffers(handle) ? 0 : -1;
}

/* flock's operations (LOCK_SH 1, LOCK_EX 2, LOCK_NB 4, LOCK_UN 8) through
   LockFileEx. Windows byte-range locks are mandatory: a lock over the data
   would stop this process's own file handles from writing pages. So, as
   flock is advisory, one byte far past any data stands for the whole file. */
int database_posix_flock(int fd, int operation)
{
    HANDLE handle = (HANDLE)_get_osfhandle(fd);
    OVERLAPPED marker = {0};
    DWORD flags = 0;

    if (handle == INVALID_HANDLE_VALUE) {
        return -1;
    }
    marker.OffsetHigh = 0x7FFFFFFF;
    if (operation & 8) {
        return UnlockFileEx(handle, 0, 1, 0, &marker) ? 0 : -1;
    }
    if (operation & 2) {
        flags |= LOCKFILE_EXCLUSIVE_LOCK;
    }
    if (operation & 4) {
        flags |= LOCKFILE_FAIL_IMMEDIATELY;
    }
    return LockFileEx(handle, flags, 0, 1, 0, &marker) ? 0 : -1;
}

#else

int database_posix_open_directory(const char *path)
{
    return open(path, O_RDONLY | O_DIRECTORY);
}

int database_posix_fsync(int fd)
{
    return fsync(fd);
}

int database_posix_flock(int fd, int operation)
{
    return flock(fd, operation);
}

#endif
