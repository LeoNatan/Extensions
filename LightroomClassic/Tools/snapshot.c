// Copies the memory that a process has allocated, without attaching to it or pausing it. It asks for the task's read port,
// which can't change anything. The process keeps running, so the copy isn't from one exact moment.
// usage: snapshot <pid> <output>, which makes <output>.bin and <output>.idx (address, size, offset in .bin, memory tag)
// Lightroom's copy can be 10 GB. Build it with build-memory-tools.sh, since it needs an entitlement.
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <stdlib.h>

extern kern_return_t task_read_for_pid(mach_port_name_t, int, mach_port_name_t*);

int main(int argc, char** argv)
{
	if(argc != 3)
	{
		puts("usage: snapshot <pid> <output>");
		return 1;
	}
	mach_port_t task = 0;
	kern_return_t error = task_read_for_pid(mach_task_self(), atoi(argv[1]), &task);
	if(error != KERN_SUCCESS)
	{
		printf("task_read_for_pid: %s\n", mach_error_string(error));
		return 1;
	}

	char path[1024];
	snprintf(path, sizeof(path), "%s.bin", argv[2]);
	FILE* memory = fopen(path, "wb");
	snprintf(path, sizeof(path), "%s.idx", argv[2]);
	FILE* index = fopen(path, "w");
	if(memory == NULL || index == NULL)
	{
		perror(path);
		return 1;
	}

	const mach_vm_size_t chunk = 16 << 20;
	char* buffer = malloc(chunk);
	mach_vm_address_t address = 0;
	mach_vm_size_t size = 0;
	natural_t depth = 0;
	unsigned long long total = 0;
	for(;;)
	{
		struct vm_region_submap_info_64 info;
		mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
		if(mach_vm_region_recurse(task, &address, &size, &depth, (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS)
		{
			break;
		}
		if(info.is_submap)
		{
			depth++;
			continue;
		}

		// Only private memory that can be written to and is in use, from malloc or without a tag.
		int tag = info.user_tag;
		if((info.protection & 3) == 3 && (tag <= 12 || tag >= 240) && info.pages_resident + info.pages_swapped_out > 0 && info.share_mode != SM_SHARED && info.share_mode != SM_TRUESHARED)
		{
			for(mach_vm_size_t offset = 0; offset < size; offset += chunk)
			{
				mach_vm_size_t length = size - offset < chunk ? size - offset : chunk, read = 0;
				if(mach_vm_read_overwrite(task, address + offset, length, (mach_vm_address_t)buffer, &read) == KERN_SUCCESS && read > 0)
				{
					if(fwrite(buffer, 1, read, memory) != read)
					{
						perror("write");
						return 1;
					}
					fprintf(index, "%llx %llx %llx %d\n", address + offset, read, total, tag);
					total += read;
				}
			}
		}
		address += size;
	}
	printf("%llu bytes\n", total);
	return fclose(memory) != 0 || fclose(index) != 0;
}
