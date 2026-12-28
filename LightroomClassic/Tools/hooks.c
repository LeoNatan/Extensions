// Lists the functions of the library's Lua code in a snapshot, and how many live closures each one has. A function without
// closures was loaded but never created, so having the code in memory doesn't show that a hook is in place.
// usage: hooks <snapshot> <library>, where <snapshot> is what was given to the snapshot tool as its output
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

typedef struct { uint64_t address, size, offset; } Region;
typedef struct { uint64_t address; uint32_t first, last; int closures; } Function;

static Region regions[100000];
static int regionCount;
static Function functions[200000];
static int functionCount;

static uint64_t addressOf(uint64_t offset)
{
	for(int i = 0; i < regionCount; i++)
	{
		if(offset >= regions[i].offset && offset < regions[i].offset + regions[i].size)
		{
			return regions[i].address + offset - regions[i].offset;
		}
	}
	return 0;
}

static int compare(const void* a, const void* b)
{
	uint64_t x = *(const uint64_t*)a, y = *(const uint64_t*)b;
	return x < y ? -1 : x > y;
}

static int compareLines(const void* a, const void* b)
{
	const Function *x = a, *y = b;
	return x->first != y->first ? (x->first < y->first ? -1 : 1) : x->last < y->last ? -1 : x->last > y->last;
}

static const uint8_t* map(const char* path, size_t* size)
{
	int fd = open(path, O_RDONLY);
	struct stat info;
	if(fd < 0 || fstat(fd, &info) != 0)
	{
		perror(path);
		exit(1);
	}
	*size = info.st_size;
	return mmap(NULL, *size, PROT_READ, MAP_PRIVATE, fd, 0);
}

static void printLine(const char* title, const char* source, uint32_t line)
{
	for(uint32_t i = 1; source != NULL && i < line; i++)
	{
		source = strchr(source, '\n');
		source = source == NULL ? NULL : source + 1;
	}
	if(source != NULL && *source != 0)
	{
		source += strspn(source, "\t");
		printf("      %s: %.*s\n", title, (int)strcspn(source, "\n"), source);
	}
}

int main(int argc, char** argv)
{
	if(argc != 3)
	{
		puts("usage: hooks <snapshot> <library>");
		return 1;
	}
	char path[1024], line[256];
	size_t size, librarySize;
	snprintf(path, sizeof(path), "%s.bin", argv[1]);
	const uint8_t* memory = map(path, &size);
	const uint8_t* library = map(argv[2], &librarySize);
	snprintf(path, sizeof(path), "%s.idx", argv[1]);
	FILE* index = fopen(path, "r");
	while(index != NULL && regionCount < 100000 && fgets(line, sizeof(line), index) != NULL)
	{
		unsigned long long address, length, offset;
		if(sscanf(line, "%llx %llx %llx", &address, &length, &offset) == 3)
		{
			regions[regionCount++] = (Region){ address, length, offset };
		}
	}

	// The chunks' name. A Lua 5.1 string has its length right before the text, and 24 bytes before the text in all.
	static uint64_t names[4096];
	int nameCount = 0;
	const char name[] = "=Extensions";
	for(const uint8_t* match = memory; (match = memmem(match, memory + size - match, name, sizeof(name))) != NULL; match++)
	{
		if(match - memory >= 24 && *(const uint64_t*)(match - 8) == sizeof(name) - 1 && nameCount < 4096)
		{
			names[nameCount++] = addressOf(match - memory) - 24;
		}
	}
	qsort(names, nameCount, sizeof(*names), compare);

	// Function prototypes (type 9) have the name at 72, and their first and last lines at 112 and 116.
	for(size_t offset = 72; offset + 48 < size; offset += 8)
	{
		uint64_t value = *(const uint64_t*)(memory + offset);
		if(value != 0 && memory[offset - 64] == 9 && bsearch(&value, names, nameCount, sizeof(*names), compare) != NULL && functionCount < 200000)
		{
			functions[functionCount++] = (Function){ addressOf(offset - 72), *(const uint32_t*)(memory + offset + 40), *(const uint32_t*)(memory + offset + 44), 0 };
		}
	}
	qsort(functions, functionCount, sizeof(*functions), compare);

	// Lua closures (type 6, not C) have their prototype at 32.
	for(size_t offset = 32; offset + 8 <= size; offset += 8)
	{
		uint64_t value = *(const uint64_t*)(memory + offset);
		Function* function = value == 0 || functionCount == 0 ? NULL : bsearch(&value, functions, functionCount, sizeof(*functions), compare);
		if(function != NULL && memory[offset - 24] == 6 && memory[offset - 22] == 0)
		{
			function->closures++;
		}
	}

	const char* hdr = memmem(library, librarySize, "local chunk = ...\nlocal getfenv, setfenv, find", 46);
	const char* sync = memmem(library, librarySize, "local package = ...\n", 20);
	qsort(functions, functionCount, sizeof(*functions), compareLines);
	printf("%d chunk names, %d functions\nThe HDR and sync code are both named \"Extensions\", so a line can be from either.\n", nameCount, functionCount);
	for(int i = 0, next; i < functionCount; i = next)
	{
		int closures = 0;
		for(next = i; next < functionCount && compareLines(&functions[i], &functions[next]) == 0; next++)
		{
			closures += functions[next].closures;
		}
		printf("lines %u-%u: %d loaded, %d live closures\n", functions[i].first, functions[i].last, next - i, closures);
		if(functions[i].first > 0)
		{
			printLine("sync", sync, functions[i].first);
			printLine("HDR", hdr, functions[i].first);
		}
	}
	return 0;
}
