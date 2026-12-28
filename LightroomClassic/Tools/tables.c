// Finds the Lua tables in a snapshot and writes <snapshot>.tab, which luaheap.py needs.
// usage: tables <snapshot>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>

typedef struct { uint64_t address, size, offset; } Region;
typedef struct { uint64_t nodes, address, count; } Table;

static Region regions[100000];
static int regionCount;

static int isInSnapshot(uint64_t address)
{
	int low = 0, high = regionCount - 1;
	while(low <= high)
	{
		int middle = (low + high) / 2;
		if(address < regions[middle].address) { high = middle - 1; }
		else if(address >= regions[middle].address + regions[middle].size) { low = middle + 1; }
		else { return 1; }
	}
	return 0;
}

static int compare(const void* a, const void* b)
{
	uint64_t x = ((const Table*)a)->nodes, y = ((const Table*)b)->nodes;
	return x < y ? -1 : x > y;
}

int main(int argc, char** argv)
{
	if(argc != 2)
	{
		puts("usage: tables <snapshot>");
		return 1;
	}
	char path[1024], line[256];
	snprintf(path, sizeof(path), "%s.idx", argv[1]);
	FILE* index = fopen(path, "r");
	snprintf(path, sizeof(path), "%s.bin", argv[1]);
	int fd = open(path, O_RDONLY);
	struct stat info;
	if(index == NULL || fd < 0 || fstat(fd, &info) != 0)
	{
		perror(argv[1]);
		return 1;
	}
	while(regionCount < 100000 && fgets(line, sizeof(line), index) != NULL)
	{
		unsigned long long address, size, offset;
		if(sscanf(line, "%llx %llx %llx", &address, &size, &offset) == 3)
		{
			regions[regionCount++] = (Region){ address, size, offset };
		}
	}
	const uint8_t* memory = mmap(NULL, info.st_size, PROT_READ, MAP_PRIVATE, fd, 0);

	// A table (type 5) has its metatable at 16, array at 24, nodes at 32, last free node at 40 and array size at 56. The
	// number of nodes is a power of two, whose exponent is at 11.
	Table* tables = NULL;
	size_t count = 0, capacity = 0;
	for(int i = 0; i < regionCount; i++)
	{
		for(uint64_t offset = 0; offset + 64 <= regions[i].size; offset += 8)
		{
			const uint8_t* p = memory + regions[i].offset + offset;
			if(p[8] != 5 || p[11] > 24 || p[9] > 0x7f)
			{
				continue;
			}
			uint64_t metatable = *(const uint64_t*)(p + 16), array = *(const uint64_t*)(p + 24), nodes = *(const uint64_t*)(p + 32), lastFree = *(const uint64_t*)(p + 40);
			if(nodes == 0 || ((nodes | metatable | array) & 7) != 0 || *(const int*)(p + 56) < 0 || lastFree < nodes || lastFree > nodes + (40ull << p[11]))
			{
				continue;
			}
			if((p[11] != 0 && !isInSnapshot(nodes)) || (metatable != 0 && !isInSnapshot(metatable)))
			{
				continue;
			}
			if(count == capacity)
			{
				capacity = capacity == 0 ? 1 << 20 : capacity * 2;
				tables = realloc(tables, capacity * sizeof(Table));
			}
			tables[count++] = (Table){ nodes, regions[i].address + offset, 1ull << p[11] };
		}
	}
	qsort(tables, count, sizeof(Table), compare);
	snprintf(path, sizeof(path), "%s.tab", argv[1]);
	FILE* output = fopen(path, "wb");
	if(output == NULL || fwrite(tables, sizeof(Table), count, output) != count || fclose(output) != 0)
	{
		perror(path);
		return 1;
	}
	printf("%zu tables\n", count);
	return 0;
}
