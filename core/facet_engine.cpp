#include "facet_engine.h"

#include <chrono>
#include <utility>

namespace diskscan {

FacetEngine::FacetEngine(Deliver deliver) : deliver_(std::move(deliver)) {}

FacetEngine::~FacetEngine() {
    {
        std::lock_guard<std::mutex> guard(lock_);
        stopping_ = true;
        hasPending_ = false;
    }
    wake_.notify_all();
    if (thread_.joinable()) thread_.join();
}

void FacetEngine::setScanner(const TreeScanner* scanner) {
    std::unique_lock<std::mutex> guard(lock_);
    hasPending_ = false;
    // The pass in flight is reading the old arena and writing the old index.
    idle_.wait(guard, [this] { return !busy_; });
    scanner_ = scanner;
    index_.reset(scanner ? new CategoryIndex(scanner->arena()) : nullptr);
}

void FacetEngine::request(const Request& request) {
    {
        std::lock_guard<std::mutex> guard(lock_);
        if (!scanner_ || stopping_) return;
        pending_ = request;
        hasPending_ = true;
        // Started on first use, so an app that never shows the pane never has
        // the thread.
        if (!thread_.joinable()) thread_ = std::thread([this] { run(); });
    }
    wake_.notify_one();
}

void FacetEngine::run() {
    for (;;) {
        Request request;
        const TreeScanner* scanner = nullptr;
        CategoryIndex* index = nullptr;
        {
            std::unique_lock<std::mutex> guard(lock_);
            wake_.wait(guard, [this] { return stopping_ || hasPending_; });
            if (stopping_) return;
            request = pending_;
            hasPending_ = false;
            scanner = scanner_;
            index = index_.get();
            busy_ = true;
        }

        auto result = std::make_shared<Result>();
        result->request = request;
        if (scanner && index) {
            const auto began = std::chrono::steady_clock::now();
            // Asked now rather than when the request was made: a folder refreshed
            // or an entry removed in between has already ended append-only, and
            // the running totals with it.
            const bool appendOnly = scanner->treeIsAppendOnly();
            result->pass = Facets::pass(scanner->arena(), index, request.wantTotals,
                                        request.selection, request.metric, request.useLogical,
                                        appendOnly);
            result->seconds =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - began).count();
        }

        {
            std::lock_guard<std::mutex> guard(lock_);
            busy_ = false;
        }
        idle_.notify_all();
        if (scanner && index && deliver_) deliver_(std::move(result));
    }
}

}  // namespace diskscan
