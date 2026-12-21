/* Container HEALTHCHECK probe: GET /healthz on 127.0.0.1:8080, exit 0 on a 200.
 *
 *   healthcheck [PORT [PATH]]
 *
 * A purpose-built probe instead of curl: no TLS or HTTP library to patch, no
 * network client left in the image for anyone else to use. */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	const char *port = argc > 1 ? argv[1] : "8080";
	const char *path = argc > 2 ? argv[2] : "/healthz";
	struct sockaddr_in addr = { .sin_family = AF_INET, .sin_port = htons((unsigned short)atoi(port)) };
	char request[512], status[16];
	size_t got = 0;
	int fd;

	alarm(2);
	if (inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) != 1)
		return 1;
	fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0 || connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0)
		return 1;
	if (snprintf(request, sizeof(request), "GET %s HTTP/1.0\r\nHost: localhost\r\n\r\n", path) >= (int)sizeof(request))
		return 1;
	if (write(fd, request, strlen(request)) < 0)
		return 1;
	while (got < 12) {
		ssize_t n = read(fd, status + got, 12 - got);
		if (n <= 0)
			return 1;
		got += (size_t)n;
	}
	/* "HTTP/1.1 200" */
	return memcmp(status, "HTTP/1.", 7) == 0 && memcmp(status + 8, " 200", 4) == 0 ? 0 : 1;
}
