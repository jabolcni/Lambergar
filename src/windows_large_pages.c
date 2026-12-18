#include <windows.h>
#include <stdint.h>

// Only the transposition table uses this allocation. The caller keeps the
// requested size; VirtualAlloc rounds the backing region up to whole pages.
void *lambergar_try_alloc_large_pages(size_t bytes) {
    SIZE_T page_size = GetLargePageMinimum();
    if (page_size == 0 || bytes == 0 || bytes > SIZE_MAX - (page_size - 1))
        return NULL;

    HANDLE token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &token))
        return NULL;

    TOKEN_PRIVILEGES enable = {0};
    enable.PrivilegeCount = 1;
    enable.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
    if (!LookupPrivilegeValueW(NULL, SE_LOCK_MEMORY_NAME, &enable.Privileges[0].Luid)) {
        CloseHandle(token);
        return NULL;
    }

    TOKEN_PRIVILEGES previous = {0};
    DWORD previous_size = sizeof(previous);
    SetLastError(ERROR_SUCCESS);
    if (!AdjustTokenPrivileges(token, FALSE, &enable, sizeof(previous), &previous, &previous_size) ||
        GetLastError() != ERROR_SUCCESS) {
        CloseHandle(token);
        return NULL;
    }

    SIZE_T rounded = (bytes + page_size - 1) / page_size * page_size;
    void *memory = VirtualAlloc(NULL, rounded,
                                MEM_RESERVE | MEM_COMMIT | MEM_LARGE_PAGES,
                                PAGE_READWRITE);

    // Keep the privilege enabled only for the allocation itself.
    if (previous.PrivilegeCount != 0)
        AdjustTokenPrivileges(token, FALSE, &previous, 0, NULL, NULL);
    CloseHandle(token);
    return memory;
}

void lambergar_free_large_pages(void *memory) {
    VirtualFree(memory, 0, MEM_RELEASE);
}
