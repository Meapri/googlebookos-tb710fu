/* SPDX-License-Identifier: Apache-2.0
 * Test-only request, intercepted by mock_ioctl before reaching the kernel.
 */
#pragma once
#define DMA_BUF_IOCTL_EXPORT_SYNC_FILE 0x4742ul
#define DMA_BUF_SYNC_READ 1
struct dma_buf_export_sync_file {
    unsigned flags;
    int fd;
};
