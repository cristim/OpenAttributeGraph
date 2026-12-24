//
//  Graph.hpp
//  OpenAttributeGraphCxx


#ifndef Graph_hpp
#define Graph_hpp

#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGUniqueID.h>
#include <OpenAttributeGraph/Private/CFRuntime.h>
#include <OpenAttributeGraphCxx/Data/ClosureFunction.hpp>
#include <atomic>

OAG_ASSUME_NONNULL_BEGIN

#if OAG_OBJC_FOUNDATION
@class NSDictionary;
#endif /* OAG_OBJC_FOUNDATION */

namespace OAG {
class Graph final {
public:
    class Context final {
    private:
        Graph * _Nullable _graph;
        const void * _Nullable _context;
        OAGUniqueID _id;
        ClosureFunction<void, OAGAttribute> _invalidation_callback;
        ClosureFunction<void> _update_callback;
        // The graph's transaction count, plus one, when an update was last asked for.
        std::atomic<uint64_t> _needsUpdateAt;
        uint32_t unknown2;
        uint32_t unknown3;
        bool _isInvalid;
    public:
        static Context &from_cf(OAGGraphRef graph) OAG_NOEXCEPT;
        Context(Graph &graph) OAG_NOEXCEPT;
        ~Context() OAG_NOEXCEPT;
        
        const bool thread_is_updating() const OAG_NOEXCEPT;

        OAGUniqueID get_id() const OAG_NOEXCEPT {
            return _id;
        }

        void set_needs_update() OAG_NOEXCEPT;
        bool needs_update() const OAG_NOEXCEPT;
        
        OAG_INLINE OAG_CONSTEXPR
        const bool has_graph() const OAG_NOEXCEPT {
            return _graph != nullptr;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const Graph &get_graph() const OAG_NOEXCEPT {
            return *_graph;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        Graph &get_graph() OAG_NOEXCEPT {
            return *_graph;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const void * _Nullable get_context() const OAG_NOEXCEPT {
            return _context;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        void set_context(const void * _Nullable context) OAG_NOEXCEPT {
            _context = context;
        }
        
        void set_invalidation_callback(ClosureFunction<void, OAGAttribute> invalidation_callback) OAG_NOEXCEPT;
        
        void set_update_callback(ClosureFunction<void> update_callback) OAG_NOEXCEPT;

        OAG_INLINE
        void notify_invalidation(OAGAttribute attribute) const OAG_NOEXCEPT {
            if (_invalidation_callback) _invalidation_callback(attribute);
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const bool isInvalid() const OAG_NOEXCEPT {
            return _isInvalid;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        void setInvalid(bool invalid) OAG_NOEXCEPT {
            _isInvalid = invalid;
        }
    };
    #if OAG_TARGET_CPU_WASM32
    static_assert(sizeof(Context) == 0x38);
    #else
    static_assert(sizeof(Context) == 0x50);
    #endif
private:
    static pthread_key_t _current_update_key;
public:
    // A rule evaluation, subgraph update or update callback on this thread, linked to the outer one.
    // OAGGraphClearUpdate sets the low bit of the thread's pointer to hide them from reads; they still count as updating.
    class UpdateScope final {
    public:
        // Does nothing for a null graph. `ref` is only compared, never followed: it may be released already.
        UpdateScope(Graph * _Nullable graph, OAGGraphRef _Nullable ref) OAG_NOEXCEPT;
        ~UpdateScope() OAG_NOEXCEPT;
        UpdateScope(const UpdateScope &) = delete;
        UpdateScope &operator=(const UpdateScope &) = delete;
    private:
        friend class Graph;
        const Graph * _Nullable _graph;
        const Context * _Nullable _context;
        void * _Nullable _previous;
        // The thread was not updating the graph yet.
        bool _outermost;
    };

    const OAGUniqueID id = OAGMakeUniqueID();
    std::atomic<uint64_t> nodes{0};
    std::atomic<uint64_t> createdNodes{0};
    std::atomic<uint64_t> subgraphs{0};
    std::atomic<uint64_t> createdSubgraphs{0};
    // Updates started on a thread that was not already updating the graph.
    std::atomic<uint64_t> transactions{0};
    std::atomic<uint64_t> updates{0};
    std::atomic<uint64_t> changes{0};
    std::atomic<uint64_t> mainThreadUpdates{0};
    std::atomic<uint64_t> needsUpdateAt{0};
    std::atomic<uint32_t> subgraphInvalidationDeferrals{0};
    std::atomic<uint64_t> deadline{UINT64_MAX};
    // Rule evaluations cancelled so far; a subgraph update stops when it grows.
    std::atomic<uint64_t> cancellations{0};

    bool deadline_passed() const OAG_NOEXCEPT;
    // The graph of the innermost update of this thread, or null outside one.
    static const Graph * _Nullable updating_graph() OAG_NOEXCEPT;

public:
    #if OAG_OBJC_FOUNDATION
    static CFTypeRef description(const Graph * _Nullable graph, NSDictionary* dic);
    #endif /* OAG_OBJC_FOUNDATION */
    
    // MARK: - pthread related
    
    OAG_INLINE OAG_CONSTEXPR
    const static pthread_key_t& current_key() OAG_NOEXCEPT {
        return _current_update_key;
    }

    // True while OAGGraphClearUpdate hides the innermost update of this thread.
    static bool updates_are_hidden() OAG_NOEXCEPT;
    
    Graph() OAG_NOEXCEPT;
    
    const void value_mark_all() const OAG_NOEXCEPT;
    
    static void trace_assertion_failure(bool, const char *, ...) OAG_NOEXCEPT;

    static void all_start_profiling(uint32_t) OAG_NOEXCEPT;
    static void all_stop_profiling() OAG_NOEXCEPT;
    void start_profiling(uint32_t) OAG_NOEXCEPT;
    void stop_profiling() OAG_NOEXCEPT;

    #if OAG_OBJC_FOUNDATION
    static void write_to_file(const Graph * _Nullable, const char * _Nullable, uint8_t) OAG_NOEXCEPT;
    #endif

    const bool thread_is_updating() const OAG_NOEXCEPT;
    const bool is_context_updating(const OAG::Graph::Context&) const OAG_NOEXCEPT;
}; /* Graph */
} /* OAG */

struct OAGGraphStorage {
    CFRuntimeBase base;
    OAG::Graph::Context context;
};

struct OAGGraphContextStorage {
    OAG::Graph::Context context;
};

OAG_ASSUME_NONNULL_END

#endif /* Graph_hpp */
