// SPDX-License-Identifier: GPL-2.0-only

#include <linux/capability.h>
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/pm_runtime.h>
#include <linux/proc_fs.h>
#include <linux/slab.h>
#include <linux/uaccess.h>

#include "venus_drm_pm.h"

struct venus_drm_pm_driver {
	u16 vendor;
	const char *name;
	const char *symbol;
};

static const struct venus_drm_pm_driver drivers[] = {
	{ PCI_VENDOR_ID_NVIDIA, "nouveau", "nouveau_venus_pm" },
	{ PCI_VENDOR_ID_ATI, "amdgpu", "amdgpu_venus_pm" },
	{ PCI_VENDOR_ID_INTEL, "xe", "xe_venus_pm" },
};

struct venus_drm_pm {
	struct pci_dev *gpu;
	const struct venus_drm_pm_driver *driver;
	struct proc_dir_entry *control;
	struct mutex lock;
	int (*transition)(struct pci_dev *, bool suspend, bool *started);
	void *driver_data;
	bool faulted;
};

static void venus_drm_pm_put(struct venus_drm_pm *pm, bool idle)
{
	struct device *dev = &pm->gpu->dev;

	if (idle && pm_runtime_enabled(dev)) {
		pm_runtime_mark_last_busy(dev);
		pm_runtime_put(dev);
	} else {
		pm_runtime_put_noidle(dev);
	}
	__symbol_put(pm->driver->symbol);
	pm->transition = NULL;
	pm->driver_data = NULL;
}

static int venus_drm_pm_suspend(struct venus_drm_pm *pm)
{
	struct device *dev = &pm->gpu->dev;
	bool started = false;
	int ret;

	if (pm->transition)
		return -EBUSY;

	pm->transition = __symbol_get(pm->driver->symbol);
	if (!pm->transition)
		return -EOPNOTSUPP;

	if (pm_runtime_enabled(dev)) {
		ret = pm_runtime_resume_and_get(dev);
		if (ret < 0) {
			__symbol_put(pm->driver->symbol);
			pm->transition = NULL;
			return ret;
		}
	} else {
		pm_runtime_get_noresume(dev);
	}

	if (pm->gpu->current_state != PCI_D0) {
		venus_drm_pm_put(pm, true);
		return -EIO;
	}

	pm->driver_data = dev_get_drvdata(dev);
	ret = pm->transition(pm->gpu, true, &started);
	if (!ret && started)
		return 0;

	if (started) {
		/* The driver may have stopped only some of its engines. */
		pm->faulted = true;
		return ret;
	}

	venus_drm_pm_put(pm, true);
	return ret ?: -EIO;
}

static int venus_drm_pm_resume(struct venus_drm_pm *pm)
{
	bool started = false;
	int ret;

	ret = pm->transition(pm->gpu, false, &started);
	if (ret) {
		pm->faulted = true;
		return ret;
	}
	venus_drm_pm_put(pm, true);
	return 0;
}

static ssize_t venus_drm_pm_write(struct file *file, const char __user *buffer,
				 size_t count, loff_t *position)
{
	struct venus_drm_pm *pm = pde_data(file_inode(file));
	struct device *dev = &pm->gpu->dev;
	char command[sizeof("suspend")];
	bool suspend;
	int ret;

	if (!capable(CAP_SYS_ADMIN))
		return -EPERM;
	if (!count || count >= sizeof(command))
		return -EINVAL;
	if (copy_from_user(command, buffer, count))
		return -EFAULT;
	command[count] = '\0';
	suspend = count == 7 && !strcmp(command, "suspend");
	if (!suspend && !(count == 6 && !strcmp(command, "resume")))
		return -EINVAL;

	/* No work enters the renderer until this transition has completed. */
	mutex_lock(&pm->lock);
	device_lock(dev);
	if (pm->faulted) {
		ret = -EIO;
	} else if (!suspend && !pm->transition) {
		/* ABORT can follow a failed preflight or VRAM preparation. */
		ret = 0;
	} else if (!dev_get_drvdata(dev) || !dev->driver || strcmp(dev->driver->name, pm->driver->name) ||
		   (pm->transition && pm->driver_data != dev_get_drvdata(dev)) ||
		   pci_channel_offline(pm->gpu) || !pci_device_is_present(pm->gpu)) {
		ret = -ENODEV;
	} else {
		ret = suspend ? venus_drm_pm_suspend(pm) : venus_drm_pm_resume(pm);
	}
	device_unlock(dev);
	mutex_unlock(&pm->lock);

	if (ret) {
		dev_err(dev, "Venus %s: %d\n", command, ret);
		return ret;
	}
	return count;
}

static const struct proc_ops venus_drm_pm_control = {
	.proc_write = venus_drm_pm_write,
};

struct venus_drm_pm *venus_drm_pm_register(struct pci_dev *gpu)
{
	struct venus_drm_pm *pm;
	size_t i;

	for (i = 0; i < ARRAY_SIZE(drivers); i++)
		if (drivers[i].vendor == gpu->vendor)
			break;
	if (i == ARRAY_SIZE(drivers))
		return NULL;

	pm = kzalloc(sizeof(*pm), GFP_KERNEL);
	if (!pm)
		return ERR_PTR(-ENOMEM);
	pm->gpu = gpu;
	pm->driver = &drivers[i];
	mutex_init(&pm->lock);
	pm->control = proc_create_data("driver/venus_gpu_power", 0200, NULL,
				       &venus_drm_pm_control, pm);
	if (!pm->control) {
		kfree(pm);
		return ERR_PTR(-ENODEV);
	}
	return pm;
}

void venus_drm_pm_unregister(struct venus_drm_pm *pm)
{
	if (!pm)
		return;
	/* procfs waits for in-flight writes before the companion drops the GPU. */
	proc_remove(pm->control);
	if (pm->transition)
		venus_drm_pm_put(pm, false);
	kfree(pm);
}
