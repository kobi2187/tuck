module _06_transitions_example;

import rt = tuck_rt;

struct tuckˑtypeˑConfig {
    string url;
}

struct tuckˑtypeˑFeed {
    string title;
}

enum tuckˑtypeˑPodcastPlayerLifecycleKind { Unloaded, Loading, Ready }

struct tuckˑtypeˑPodcastPlayerLifecycle_Unloaded {
    tuckˑtypeˑConfig config;
}

struct tuckˑtypeˑPodcastPlayerLifecycle_Loading {
    tuckˑtypeˑConfig config;
    long progress;
}

struct tuckˑtypeˑPodcastPlayerLifecycle_Ready {
    tuckˑtypeˑConfig config;
    tuckˑtypeˑFeed feed;
}

struct tuckˑtypeˑPodcastPlayerLifecycle {
    tuckˑtypeˑPodcastPlayerLifecycleKind kind;
    union {
        tuckˑtypeˑPodcastPlayerLifecycle_Unloaded tuckˑvariantˑunloaded;
        tuckˑtypeˑPodcastPlayerLifecycle_Loading tuckˑvariantˑloading;
        tuckˑtypeˑPodcastPlayerLifecycle_Ready tuckˑvariantˑready;
    }
    void tuckFree() {
        switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: rt.tuckDrop(tuckˑvariantˑunloaded.config); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: rt.tuckDrop(tuckˑvariantˑloading.config); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: rt.tuckDrop(tuckˑvariantˑready.config); rt.tuckDrop(tuckˑvariantˑready.feed); break;
        default: break;
        }
    }
    tuckˑtypeˑPodcastPlayerLifecycle tuckDup() {
        tuckˑtypeˑPodcastPlayerLifecycle r = this;
        final switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: r.tuckˑvariantˑunloaded = rt.tuckCopy(tuckˑvariantˑunloaded); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: r.tuckˑvariantˑloading = rt.tuckCopy(tuckˑvariantˑloading); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: r.tuckˑvariantˑready = rt.tuckCopy(tuckˑvariantˑready); break;
        }
        return r;
    }
    bool opEquals(const tuckˑtypeˑPodcastPlayerLifecycle o) const {
        if (kind != o.kind) return false;
        final switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: return tuckˑvariantˑunloaded == o.tuckˑvariantˑunloaded;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: return tuckˑvariantˑloading == o.tuckˑvariantˑloading;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: return tuckˑvariantˑready == o.tuckˑvariantˑready;
        }
    }
    ref inout(tuckˑtypeˑConfig) tuckˑtypeˑPodcastPlayerLifecycleˑconfigˑUnloaded() inout return {
        switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: return tuckˑvariantˑunloaded.config;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: return tuckˑvariantˑloading.config;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: return tuckˑvariantˑready.config;
        default: assert(0, "unreachable variant");
        }
    }
}

