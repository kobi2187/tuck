module mod_seq;

import rt = tuck_rt;
alias TuckResult = rt.TuckResult;

T at(T)(T[] items, long index) {
    return rt.at(items, index);
}

void setAt(T)(T[] items, long index, T value) {
    rt.setAt(items, index, value);
}

rt.TuckResult!(T) takeOut(T)(TuckResult!(T)[] items, long index) {
    return rt.takeOut(items, index);
}

void swap(T)(T[] items, long a, long b) {
    rt.swap(items, a, b);
}

T[] push(T)(T[] items, T value) {
    return rt.push(items, value);
}

long count(T)(T[] items) {
    return rt.count(items);
}

long len(T)(T items) {
    return rt.getLength(items);
}


