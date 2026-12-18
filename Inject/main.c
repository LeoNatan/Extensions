//
//  main.c
//  Inject
//
//  Created by Léo Natan on 12/18/26.
//

// Runs as root from the com.LeoNatan.Inject LaunchDaemon, so it is already running when someone logs in. A LaunchAgent
// runs too late: launchd loads third-party agents seconds after the login session starts, by which time the Dock, Finder,
// Control Center, login items and restored apps have all launched without the dylib.
//
// launchd gives a new login session (the gui/<uid> domain) no environment of its own: it copies nothing from the user
// domain, and loginwindow passes none. So as soon as the user's audit session starts, this asks launchd to set the
// variables in gui/<uid> directly, the same request `launchctl setenv` sends from inside the session, retrying until
// loginwindow has created the domain and launchd has set it up as a user domain. Then it runs the injection script, which
// restarts any agent that launched first.
//
// Usage: com.LeoNatan.Inject <uid> <dylib path> <injection script>

#include <bsm/audit_session.h>
#include <errno.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <xpc/xpc.h>

typedef void* xpc_pipe_t;
extern xpc_pipe_t xpc_pipe_create_from_port(mach_port_t port, uint64_t flags);
extern int _xpc_pipe_interface_routine(xpc_pipe_t pipe, uint64_t routine, xpc_object_t message, xpc_object_t* reply, uint64_t flags);
extern const char* xpc_strerror(int error);

extern char** environ;

// launchctl's setenv: subsystem 3, routine 0x333. The domain is named by type and handle; type 8 is gui, its handle the uid.
static const uint64_t LNSetEnvironmentRoutine = 0x333;
static const uint64_t LNGUIDomainType = 8;
// Until loginwindow creates the domain, launchd can't find it. For a moment after, the domain exists but isn't set up as a user
// domain yet, and refuses the request as unsupported.
static const int LNDomainNotFound = 112;
static const int LNDomainNotReady = 125;
static const double LNWaitForDomainSeconds = 60;

static void LNLog(const char* format, ...)
{
	struct timeval now;
	gettimeofday(&now, NULL);
	char time[32];
	strftime(time, sizeof(time), "%F %T", localtime(&now.tv_sec));
	printf("%s.%03d ", time, (int)(now.tv_usec / 1000));
	va_list args;
	va_start(args, format);
	vprintf(format, args);
	va_end(args);
	printf("\n");
}

static double LNNow(void)
{
	struct timespec now;
	clock_gettime(CLOCK_MONOTONIC, &now);
	return now.tv_sec + now.tv_nsec / 1e9;
}

static int LNSetGUIEnvironment(uid_t uid, const char* dylib)
{
	static xpc_pipe_t pipe;
	if(pipe == NULL)
	{
		pipe = xpc_pipe_create_from_port(bootstrap_port, 0);
	}

	xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
	xpc_dictionary_set_uint64(message, "type", LNGUIDomainType);
	xpc_dictionary_set_uint64(message, "handle", uid);
	xpc_object_t variables = xpc_dictionary_create(NULL, NULL, 0);
	xpc_dictionary_set_string(variables, "DYLD_INSERT_LIBRARIES", dylib);
	// An app's own XPC services start with a clean environment; xpcproxy passes them the app's __XPC_-prefixed variables,
	// without the prefix.
	xpc_dictionary_set_string(variables, "__XPC_DYLD_INSERT_LIBRARIES", dylib);
	xpc_dictionary_set_value(message, "envvars", variables);

	xpc_object_t reply = NULL;
	int result = _xpc_pipe_interface_routine(pipe, LNSetEnvironmentRoutine, message, &reply, 6);
	if(result == 0 && reply != NULL)
	{
		result = (int)xpc_dictionary_get_int64(reply, "error");
	}

	xpc_release(variables);
	xpc_release(message);
	if(reply != NULL)
	{
		xpc_release(reply);
	}

	return result;
}

static void LNRunScript(const char* script, uid_t uid)
{
	char uidString[16];
	snprintf(uidString, sizeof(uidString), "%u", uid);
	char* const args[] = { "/bin/zsh", (char*)script, "--missing", uidString, NULL };
	pid_t pid;
	int result = posix_spawn(&pid, "/bin/zsh", NULL, NULL, args, environ);
	if(result != 0)
	{
		LNLog("Could not run %s: %s", script, strerror(result));
	}
}

int main(int argc, char** argv)
{
	if(argc != 4)
	{
		fprintf(stderr, "Usage: %s <uid> <dylib path> <injection script>\n", argv[0]);
		return 2;
	}

	uid_t uid = (uid_t)strtoul(argv[1], NULL, 10);
	const char* dylib = argv[2];
	const char* script = argv[3];

	setvbuf(stdout, NULL, _IOLBF, 0);
	// The script runs in the background; let the kernel reap it.
	signal(SIGCHLD, SIG_IGN);

	au_sdev_handle_t* sessions = au_sdev_open(AU_SDEVF_ALLSESSIONS);
	if(sessions == NULL)
	{
		LNLog("Could not open the audit session device: %s", strerror(errno));
		return 1;
	}

	// Started while the user is logged in: when installed, or after launchd restarted it.
	int result = LNSetGUIEnvironment(uid, dylib);
	if(result == 0)
	{
		LNLog("Started; set the variables in the existing gui/%u", uid);
		LNRunScript(script, uid);
	}
	else
	{
		LNLog("Started; waiting for gui/%u (%d: %s)", uid, result, xpc_strerror(result));
	}

	au_asid_t handledSession = AU_ASSIGN_ASID;
	while(true)
	{
		int event;
		auditinfo_addr_t info;
		if(au_sdev_read_aia(sessions, &event, &info) != 0)
		{
			LNLog("Could not read an audit session event: %s", strerror(errno));
			sleep(1);
			continue;
		}

		if(info.ai_auid != uid || (event != AUE_SESSION_START && event != AUE_SESSION_UPDATE) || info.ai_asid == handledSession)
		{
			continue;
		}

		double start = LNNow();
		unsigned attempts = 0;
		do
		{
			attempts += 1;
			result = LNSetGUIEnvironment(uid, dylib);
			if(result != LNDomainNotFound && result != LNDomainNotReady)
			{
				break;
			}
			usleep(100);
		}
		while(LNNow() - start < LNWaitForDomainSeconds);

		if(result != 0)
		{
			LNLog("Audit session %d (%s): could not set the variables in gui/%u after %u attempts: %d: %s", info.ai_asid, event == AUE_SESSION_START ? "start" : "update", uid, attempts, result, xpc_strerror(result));
			continue;
		}

		handledSession = info.ai_asid;
		LNLog("Audit session %d (%s): set the variables in gui/%u after %u attempts, %.1f ms", info.ai_asid, event == AUE_SESSION_START ? "start" : "update", uid, attempts, (LNNow() - start) * 1000);
		LNRunScript(script, uid);
	}
}
