module mod_shapes_42_net_echo;

struct TRec_fd(T_fd) {
    T_fd fd;
}

struct TRec_host_port(T_host, T_port) {
    T_host host;
    T_port port;
}

struct TRec_data(T_data) {
    T_data data;
}

struct TRec_sent(T_sent) {
    T_sent sent;
}

struct TRec_data_host_port(T_data, T_host, T_port) {
    T_data data;
    T_host host;
    T_port port;
}

