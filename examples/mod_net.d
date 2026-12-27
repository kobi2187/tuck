module mod_net;

import rt = tuck_rt;
import tuckˑmodˑshapes_42_net_echo = mod_shapes_42_net_echo;

enum tuckˑtypeˑNetError { Refused, AddressInUse, Unreachable, Closed, IoFailed }

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)) listen(long port) {
    return rt.listen!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)))(port);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)) accept(long fd) {
    return rt.accept!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)))(fd);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_host_port!(string, long)) peerOf(long fd) {
    return rt.peerOf!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_host_port!(string, long)))(fd);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)) connect(string host, long port) {
    return rt.connect!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)))(host, port);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_data!(string)) recv(long fd, long max) {
    return rt.recv!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_data!(string)))(fd, max);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_sent!(long)) send(long fd, string data) {
    return rt.send!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_sent!(long)))(fd, data);
}

void shutdown(long fd) {
    rt.shutdown(fd);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)) bindUdp(long port) {
    return rt.bindUdp!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_fd!(long)))(port);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_data_host_port!(string, string, long)) recvFrom(long fd, long max) {
    return rt.recvFrom!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_data_host_port!(string, string, long)))(fd, max);
}

rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_sent!(long)) sendTo(long fd, string host, long port, string data) {
    return rt.sendTo!(rt.TuckResult!(tuckˑmodˑshapes_42_net_echo.TRec_sent!(long)))(fd, host, port, data);
}

void close(long fd) {
    rt.close(fd);
}


