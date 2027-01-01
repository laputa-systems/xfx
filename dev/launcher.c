/*
 * xfx command dispatcher: exec the pinned XSH runtime on the entry script for
 * the requested command, without spawning an interpreter twice.
 */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

static int self_path(char *out, size_t len) {
#ifdef __APPLE__
  char raw[PATH_MAX];
  uint32_t size = (uint32_t)sizeof raw;
  if (_NSGetExecutablePath(raw, &size) != 0) return 0;
  return realpath(raw, out) != NULL;
#else
  ssize_t n = readlink("/proc/self/exe", out, len - 1);
  if (n <= 0 || (size_t)n >= len) return 0;
  out[n] = '\0';
  return 1;
#endif
}

static int in_list(const char *value, const char *const *items) {
  for (int i = 0; items[i]; i++) {
    if (!strcmp(value, items[i])) return 1;
  }
  return 0;
}

static const char *entry_for(int argc, char **argv) {
  static const char *const help_words[] = {"--version", "-h", "--help", NULL};
  static const char *const help_commands[] = {"ask", "acp", "tui", "trust", "observe", "subscription", "stencil", "status", "doctor", NULL};
  static const char *const profile_help_commands[] = {"ask", "acp", "tui", "trust", "observe", "status", "doctor", "stencil", NULL};
  int help = 0;
  if (argc <= 1) {
    return "stencil";
  } else if (argc == 2 && in_list(argv[1], help_words)) {
    help = 1;
  } else if (argc == 3 && in_list(argv[1], help_commands) && (!strcmp(argv[2], "-h") || !strcmp(argv[2], "--help"))) {
    help = 1;
  } else if (argc == 5 && !strcmp(argv[1], "--profile") && in_list(argv[3], profile_help_commands) &&
             (!strcmp(argv[4], "-h") || !strcmp(argv[4], "--help"))) {
    help = 1;
  }
  if (help) return "info";
  const char *command = argv[1];
  if (!strcmp(argv[1], "--profile")) {
    command = argc > 3 ? argv[3] : "";
  }
  if (!strcmp(command, "status") || !strcmp(command, "doctor") || !strcmp(command, "trust")) return "info";
  if (!strcmp(command, "subscription")) return "subscription";
  if (!strcmp(command, "stencil")) return "stencil";
  if (!strcmp(command, "acp")) return "acp";
  if (!strcmp(command, "tui")) return "tui";
  if (!strcmp(command, "settings")) return "settings";
  if (!strcmp(command, "observe")) return "observe";
  if (!strcmp(command, "mcp")) return "mcp";
  return "ask";
}

int main(int argc, char **argv) {
  char exe[PATH_MAX];
  if (!self_path(exe, sizeof exe)) {
    fprintf(stderr, "xfx: cannot locate the launcher\n");
    return 1;
  }
  char *slash = strrchr(exe, '/');
  if (!slash) {
    fprintf(stderr, "xfx: cannot locate the launcher directory\n");
    return 1;
  }
  *slash = '\0';
  char xsh[PATH_MAX];
  char entry[PATH_MAX];
  if (snprintf(xsh, sizeof xsh, "%s/bin/xsh", exe) >= (int)sizeof xsh ||
      snprintf(entry, sizeof entry, "%s/src/entry_%s.xsh", exe, entry_for(argc, argv)) >= (int)sizeof entry) {
    fprintf(stderr, "xfx: launcher path too long\n");
    return 1;
  }
  char **next = calloc((size_t)argc + 3, sizeof(char *));
  if (!next) return 1;
  next[0] = xsh;
  next[1] = entry;
  next[2] = "--";
  for (int i = 1; i < argc; i++) next[i + 2] = argv[i];
  execv(xsh, next);
  fprintf(stderr, "xfx: exec failed: %s\n", xsh);
  return 1;
}
