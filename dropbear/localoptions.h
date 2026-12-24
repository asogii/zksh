// Auth & runtime
#define DROPBEAR_SVR_PASSWORD_AUTH 0
#define DROPBEAR_CLI_PASSWORD_AUTH 0
#define DROPBEAR_SMALL_CODE 0
#define DROPBEAR_MLKEM768 0
#define DROPBEAR_X11FWD 0
#define INETD_MODE 0
#define LOG_COMMANDS 0
#define DEBUG_TRACE 0
#define DO_MOTD 0
#define DROPBEAR_REEXEC 0

// Network
#define DROPBEAR_DEFPORT "2222"
#define DEFAULT_RECV_WINDOW 262144

// Paths (XDG under /mnt/us/home)
#define DEFAULT_PATH "/mnt/us/home/.local/bin:/mnt/us/koreader:/usr/sbin:/usr/bin:/sbin:/bin"
#define DEFAULT_ROOT_PATH "/mnt/us/home/.local/bin:/mnt/us/koreader:/usr/sbin:/usr/bin:/sbin:/bin"
#define DROPBEAR_PATH_SSH_PROGRAM "/mnt/us/koreader/dbclient"
#define SFTPSERVER_PATH "/mnt/us/koreader/sftp-server"
#define DROPBEAR_PIDFILE "/tmp/dropbear_koreader.pid"

// Host keys (absolute paths eliminate the need for nochdir-hack.patch)
#define RSA_PRIV_FILENAME "/mnt/us/home/.config/ssh/dropbear_rsa_host_key"
#define ECDSA_PRIV_FILENAME "/mnt/us/home/.config/ssh/dropbear_ecdsa_host_key"
#define ED25519_PRIV_FILENAME "/mnt/us/home/.config/ssh/dropbear_ed25519_host_key"
