// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <vulkan/vulkan.h>

static void print_field(const char *field)
{
    for (const unsigned char *c = (const unsigned char *)field; *c; ++c) {
        putchar(*c < 0x20 || *c == 0x7f ? ' ' : *c);
    }
}

int main(void)
{
    const VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "Venus vGPU Settings",
        .apiVersion = VK_API_VERSION_1_2,
    };
    const char *extensions[] = { VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME };
    const VkInstanceCreateInfo create = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
        .flags = VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR,
        .enabledExtensionCount = 1,
        .ppEnabledExtensionNames = extensions,
    };
    VkInstance instance;
    if (vkCreateInstance(&create, NULL, &instance) != VK_SUCCESS) {
        return 1;
    }

    uint32_t count = 0;
    VkResult result = vkEnumeratePhysicalDevices(instance, &count, NULL);
    VkPhysicalDevice *devices = count ? calloc(count, sizeof(*devices)) : NULL;
    if (result == VK_SUCCESS && devices) {
        result = vkEnumeratePhysicalDevices(instance, &count, devices);
        if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
            for (uint32_t i = 0; i < count; ++i) {
                VkPhysicalDeviceDriverProperties driver = {
                    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES,
                };
                VkPhysicalDeviceIDProperties id = {
                    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES,
                };
                VkPhysicalDeviceProperties2 props = {
                    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
                    .pNext = &id,
                };
                vkGetPhysicalDeviceProperties(devices[i], &props.properties);
                if (props.properties.apiVersion >= VK_API_VERSION_1_2) {
                    id.pNext = &driver;
                }
                vkGetPhysicalDeviceProperties2(devices[i], &props);
                for (size_t j = 0; j < VK_UUID_SIZE; ++j) {
                    printf("%02x", id.deviceUUID[j]);
                }
                for (size_t j = 0; j < VK_UUID_SIZE; ++j) {
                    printf("%02x", id.driverUUID[j]);
                }
                putchar('\t');
                print_field(props.properties.deviceName);
                putchar('\t');
                print_field(driver.driverName);
                putchar('\n');
            }
        }
    }
    free(devices);
    vkDestroyInstance(instance, NULL);
    return result == VK_SUCCESS || result == VK_INCOMPLETE ? 0 : 1;
}
