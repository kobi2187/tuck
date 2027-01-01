module _04_sum_types_interface;

import rt = tuck_rt;

struct tuckˑtypeˑConfig {
    string url;
}

struct tuckˑtypeˑFeed {
    string title;
}

struct tuckˑtypeˑAudioPlayer {
    long volume;
}

struct tuckˑtypeˑNetworkClient {
    uint timeout;
}

struct tuckˑtypeˑEpisode {
    string name;
}

struct tuckˑtypeˑPair {
    string key;
    string val;
}

enum tuckˑtypeˑPodcastPlayerLifecycleKind { Unloaded, Loading, Ready, Error }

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
    tuckˑtypeˑAudioPlayer audio;
}

struct tuckˑtypeˑPodcastPlayerLifecycle_Error {
    tuckˑtypeˑConfig config;
    string reason;
}

struct tuckˑtypeˑPodcastPlayerLifecycle {
    tuckˑtypeˑPodcastPlayerLifecycleKind kind;
    union {
        tuckˑtypeˑPodcastPlayerLifecycle_Unloaded tuckˑvariantˑunloaded;
        tuckˑtypeˑPodcastPlayerLifecycle_Loading tuckˑvariantˑloading;
        tuckˑtypeˑPodcastPlayerLifecycle_Ready tuckˑvariantˑready;
        tuckˑtypeˑPodcastPlayerLifecycle_Error tuckˑvariantˑerror;
    }
    void tuckFree() {
        switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: rt.tuckDrop(tuckˑvariantˑunloaded.config); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: rt.tuckDrop(tuckˑvariantˑloading.config); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: rt.tuckDrop(tuckˑvariantˑready.config); rt.tuckDrop(tuckˑvariantˑready.feed); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Error: rt.tuckDrop(tuckˑvariantˑerror.config); rt.tuckDrop(tuckˑvariantˑerror.reason); break;
        default: break;
        }
    }
    tuckˑtypeˑPodcastPlayerLifecycle tuckDup() {
        tuckˑtypeˑPodcastPlayerLifecycle r = this;
        final switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: r.tuckˑvariantˑunloaded = rt.tuckCopy(tuckˑvariantˑunloaded); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: r.tuckˑvariantˑloading = rt.tuckCopy(tuckˑvariantˑloading); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: r.tuckˑvariantˑready = rt.tuckCopy(tuckˑvariantˑready); break;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Error: r.tuckˑvariantˑerror = rt.tuckCopy(tuckˑvariantˑerror); break;
        }
        return r;
    }
    bool opEquals(const tuckˑtypeˑPodcastPlayerLifecycle o) const {
        if (kind != o.kind) return false;
        final switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: return tuckˑvariantˑunloaded == o.tuckˑvariantˑunloaded;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: return tuckˑvariantˑloading == o.tuckˑvariantˑloading;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: return tuckˑvariantˑready == o.tuckˑvariantˑready;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Error: return tuckˑvariantˑerror == o.tuckˑvariantˑerror;
        }
    }
    ref inout(tuckˑtypeˑConfig) tuckˑtypeˑPodcastPlayerLifecycleˑconfigˑUnloaded() inout return {
        switch (kind) {
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Unloaded: return tuckˑvariantˑunloaded.config;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Loading: return tuckˑvariantˑloading.config;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Ready: return tuckˑvariantˑready.config;
        case tuckˑtypeˑPodcastPlayerLifecycleKind.Error: return tuckˑvariantˑerror.config;
        default: assert(0, "unreachable variant");
        }
    }
}

// interface Storable: no satisfying types

tuckˑobjectˑPodcastApp tuckˑfnˑloadEpisode(tuckˑobjectˑPodcastApp self, tuckˑtypeˑEpisode episode) {
    return self;
}

void tuckˑfnˑstartAudio(tuckˑobjectˑPodcastApp self) {
    return;
}

struct tuckˑobjectˑPodcastApp {
    long volume;
    uint timeout;
}

rt.TuckResult!(rt.TuckUnit) tuckˑobjectˑPodcastAppˑsetMany(tuckˑobjectˑPodcastApp self, tuckˑtypeˑPair[] pairs) {
    rt.tuckPending("setMany", false, true);
    return rt.terr!(rt.TuckUnit)(0x29C502AA /* NotImplemented */);
}

void tuckˑobjectˑPodcastAppˑplay(ref tuckˑobjectˑPodcastApp self, tuckˑtypeˑEpisode episode) {
    tuckˑobjectˑPodcastApp tuckChain1 = self;
    tuckChain1 = tuckˑfnˑloadEpisode(tuckChain1, episode);
    tuckˑfnˑstartAudio(tuckChain1);
}


