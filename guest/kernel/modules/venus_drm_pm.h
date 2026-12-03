/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef VENUS_DRM_PM_H
#define VENUS_DRM_PM_H

struct pci_dev;
struct venus_drm_pm;

struct venus_drm_pm *venus_drm_pm_register(struct pci_dev *gpu);
void venus_drm_pm_unregister(struct venus_drm_pm *pm);

#endif
