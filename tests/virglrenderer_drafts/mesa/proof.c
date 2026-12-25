/* SPDX-License-Identifier: Apache-2.0
 * Test-only producer of the host layout evidence introduced by draft 1.
 * Keep the private renderer definition separate from the test encoder's.
 */
#include "virgl_resource.h"
#include <assert.h>
void e2e_prove(uint32_t handle, uint32_t pitch)
{
    struct virgl_resource *res = virgl_resource_lookup(handle);
    assert(res);
    res->vulkan_info.linear = (struct virgl_resource_linear_layout){true, 32, 32, pitch, 0};
}
