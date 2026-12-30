//! ModelSwitcher — the active model state (name buffer, backend, lazily
//! built providers, parked retired providers) plus the settings-reload
//! satellites that swap settings in place. Carved out of repl.zig
//! (P1 step 7a, pure move); repl.zig re-exports the type.

const std = @import("std");
const llm = @import("../llm/mod.zig");
const config_mod = @import("../config.zig");
const logger = @import("../util/log.zig");

const allocator = std.heap.smp_allocator; // same stateless global as repl.zig

/// Active model state — holds the current model name and the provider instance.
pub const ModelSwitcher = struct {
    model_name_buf: [64]u8 = undefined,
    model_name_len: usize = 0,
    backend: llm.BackendType,
    io: std.Io,
    /// 堆分配(2026-11-20 段错误修复):std.http.Client 连接池节点持
    /// `client: *Client` 反向指针,destroy 经它读 allocator——按值拷贝
    /// provider(退役曾 memcpy)即悬垂,第二次 /model 崩 0x18。堆地址
    /// 终身不变,retire 只做零拷贝指针转移。
    openai_provider: ?*llm.OpenAIProvider = null,
    claude_provider: ?*llm.ClaudeProvider = null,
    ollama_provider: ?*llm.OllamaProvider = null,
    /// A provider retired by a model switch but NOT deinit'd yet: a
    /// detached pending-extraction worker (bounded deadline abandon) may still be
    /// running a request on it — deinit-ing in place was a use-after-free
    /// on /model switches. Parked here and freed at switcher deinit
    /// (process exit). At most one detached worker exists at a time, so
    /// one slot suffices.
    retired: ?RetiredProvider = null,
    settings: config_mod.Settings,

    const RetiredProvider = union(enum) {
        openai: *llm.OpenAIProvider,
        claude: *llm.ClaudeProvider,
        ollama: *llm.OllamaProvider,
    };

    const Self = @This();

    pub fn modelName(self: *const Self) []const u8 {
        return self.model_name_buf[0..self.model_name_len];
    }

    /// 当前模型支不支持图片（三态，见 provider.imageSupport）。
    pub fn imageSupport(self: *const Self) llm.provider.ImageSupport {
        return llm.provider.imageSupport(self.modelName(), self.backend);
    }

    /// Park the current provider of `backend` into the retired slot instead
    /// of deinit-ing it (the slot is nulled either way, so getProvider
    /// rebuilds with the new model name — semantics unchanged).
    fn retireProvider(self: *Self, backend: llm.BackendType) void {
        if (self.retired != null) self.freeRetired(); // previous retiree must die now
        switch (backend) {
            .openai => if (self.openai_provider) |p| {
                self.retired = .{ .openai = p };
                self.openai_provider = null;
            },
            .claude => if (self.claude_provider) |p| {
                self.retired = .{ .claude = p };
                self.claude_provider = null;
            },
            .ollama => if (self.ollama_provider) |p| {
                self.retired = .{ .ollama = p };
                self.ollama_provider = null;
            },
        }
    }

    fn freeRetired(self: *Self) void {
        if (self.retired) |r| {
            switch (r) {
                .openai => |p| {
                    p.deinit();
                    allocator.destroy(p);
                },
                .claude => |p| {
                    p.deinit();
                    allocator.destroy(p);
                },
                .ollama => |p| {
                    p.deinit();
                    allocator.destroy(p);
                },
            }
            self.retired = null;
        }
    }

    /// Backend routing, in priority order:
    ///   1. known-model table entry (authoritative — an override must not
    ///      hijack claude-*/gpt-*/table models after pinning a custom name)
    ///   2. recognizable name prefixes (claude-*, gpt-*, …)
    ///   3. explicit settings.default_backend — rescues UNRECOGNIZED names
    ///      (glm-4.6, deepseek-v3, …) into a configured compatible gateway
    ///   4. Ollama fallback (the old behavior)
    pub fn effectiveBackend(self: *const Self, model: []const u8) llm.BackendType {
        if (llm.findKnownModel(model)) |entry| return entry.backend;
        const detected = llm.detectBackend(model);
        if (detected != .ollama) return detected;
        if (self.settings.default_backend) |b| {
            if (std.meta.stringToEnum(llm.BackendType, b)) |be| return be;
        }
        return .ollama;
    }

    pub fn init(settings: config_mod.Settings, io: std.Io) Self {
        const model = settings.default_model;
        const len = @min(model.len, 64);
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..len], model[0..len]);
        var switcher = Self{
            .model_name_buf = buf,
            .model_name_len = len,
            .backend = llm.detectBackend(model),
            .io = io,
            .settings = settings,
        };
        switcher.backend = switcher.effectiveBackend(model);
        return switcher;
    }

    pub fn deinit(self: *Self) void {
        if (self.openai_provider) |p| {
            p.deinit();
            allocator.destroy(p);
        }
        if (self.claude_provider) |p| {
            p.deinit();
            allocator.destroy(p);
        }
        if (self.ollama_provider) |p| {
            p.deinit();
            allocator.destroy(p);
        }
        self.freeRetired();
    }

    /// Switch to a new model. Returns error if API key is missing.
    pub fn switchModel(self: *Self, new_model: []const u8) !void {
        const new_backend = self.effectiveBackend(new_model);

        // Validate API key availability before switching
        switch (new_backend) {
            .openai => {
                if (self.settings.api_keys.openai == null) {
                    return error.MissingApiKey;
                }
            },
            .claude => {
                if (self.settings.api_keys.anthropic == null) {
                    return error.MissingApiKey;
                }
            },
            .ollama => {},
        }

        // Park the old provider of the same backend type in `retired`
        // (deinit-in-place was a UAF for a detached extraction worker
        // still mid-request on it; see retireProvider).
        self.retireProvider(new_backend);

        // Re-pin the backend without changing the name may pass the CURRENT
        // name back in (switchModel(modelName()) from the gateway pin flow):
        // skip the copy — @memcpy with aliasing src/dst is a panic in Zig.
        if (!std.mem.eql(u8, new_model[0..@min(new_model.len, 64)], self.modelName())) {
            const len = @min(new_model.len, 64);
            @memcpy(self.model_name_buf[0..len], new_model[0..len]);
            self.model_name_len = len;
        }
        self.backend = new_backend;

        logger.info("Model switched: {s} (backend={s})", .{ new_model, @tagName(new_backend) });
    }

    /// Get or create the provider for the current model.
    pub fn getProvider(self: *Self) !llm.Provider {
        switch (self.backend) {
            .openai => {
                if (self.openai_provider == null) {
                    const api_key = self.settings.api_keys.openai orelse return error.MissingApiKey;
                    const p = allocator.create(llm.OpenAIProvider) catch return error.OutOfMemory;
                    // 一次性写入堆槽位（此刻连接池为空、无反向指针）——
                    // 之后 provider 地址不再变，见字段注释。
                    p.* = llm.OpenAIProvider.init(allocator, self.io, .{
                        .api_key = api_key,
                        .model = self.modelName(),
                        .base_url = self.settings.api_keys.openai_base_url orelse "https://api.openai.com/v1",
                    });
                    self.openai_provider = p;
                }
                return self.openai_provider.?.toProvider();
            },
            .claude => {
                if (self.claude_provider == null) {
                    const api_key = self.settings.api_keys.anthropic orelse return error.MissingApiKey;
                    const p = allocator.create(llm.ClaudeProvider) catch return error.OutOfMemory;
                    p.* = llm.ClaudeProvider.init(allocator, self.io, .{
                        .api_key = api_key,
                        .model = self.modelName(),
                        .base_url = self.settings.api_keys.anthropic_base_url orelse "https://api.anthropic.com",
                    });
                    self.claude_provider = p;
                }
                return self.claude_provider.?.toProvider();
            },
            .ollama => {
                if (self.ollama_provider == null) {
                    const p = allocator.create(llm.OllamaProvider) catch return error.OutOfMemory;
                    p.* = llm.OllamaProvider.init(allocator, self.io, .{
                        .model = self.modelName(),
                        .base_url = self.settings.api_keys.ollama_host,
                        // 服务端上下文 = ziv 的有效窗口（切换模型时 provider 重建，随之更新）。
                        .num_ctx = llm.provider.effectiveContextWindow(self.modelName(), .ollama, self.settings.context_window),
                    });
                    self.ollama_provider = p;
                }
                return self.ollama_provider.?.toProvider();
            },
        }
    }

    pub fn backendLabel(self: *const Self) []const u8 {
        return switch (self.backend) {
            .openai => "OpenAI",
            .claude => "Claude",
            .ollama => "Ollama",
        };
    }

    /// F2②（2026-11-15）：settings.context_window > 0 时优先于静态表。静态
    /// 表（provider.contextEstimate）对表外模型一律按 32K 算（真窗口更大
    /// → 过早压缩、摘要套摘要信息衰减），对表内但实际窗口更小的变体会撞
    /// 400——用户显式配置的窗口永远最准。显示与梯子共用此口径。
    /// pub（2026-11-27）：/context 的显示也走它——此前 /context 按写死的
    /// 128K 算占用，和提示符里的百分比、压缩梯子两套口径。
    /// 2026-12-29 P65 Phase A3：从 repl.zig 搬来（纯移动，改成方法）。
    pub fn effectiveContextCeiling(self: *ModelSwitcher) u32 {
        return llm.provider.effectiveContextWindow(self.modelName(), self.backend, self.settings.context_window);
    }
};

/// Swap in freshly loaded (hot-reloaded) settings, dropping cached providers
/// whose credentials changed so the next getProvider() rebuilds them.
///
/// 为什么这里立即 deinit 而不是像 retireProvider 那样延迟一代（2026-12-30 审计
/// 核对，用户要求标注）：UAF 要成立，重载那一刻必须有别的线程握着 switcher 缓存
/// 的 provider。实际：热重载只在提示符循环顶（repl.zig 的 settings 指纹分支）发生，
/// 那时回合已结束；流式 pump 线程在 streamComplete 返回前等到 isDone()；子代理
/// （agent_dispatch.ProviderStorage）和后台提取（memory_ops.backgroundLlmConfig 拷贝
/// 配置）各建自己的 provider。没有任何线程能在这个时刻持有它。
/// 若将来把热重载搬进回合内、或让提取复用这里的 provider，此处必须改走 retireProvider。
pub fn applyReloadedSettings(switcher: *ModelSwitcher, fresh: config_mod.Settings) void {
    invalidateStaleProviders(switcher, &fresh);
    switcher.settings = fresh;
}

/// Old settings slices are intentionally not freed: reloads happen once per
/// external file edit (rare), and a bounded leak is cheaper than retrofitting
/// ownership through every Settings consumer.
fn invalidateStaleProviders(switcher: *ModelSwitcher, fresh: *const config_mod.Settings) void {
    const differs = struct {
        fn f(a: ?[]const u8, b: ?[]const u8) bool {
            if (a == null and b == null) return false;
            if (a == null or b == null) return true;
            return !std.mem.eql(u8, a.?, b.?);
        }
    }.f;
    const old = switcher.settings;
    if (switcher.openai_provider != null and
        (differs(old.api_keys.openai, fresh.api_keys.openai) or
            differs(old.api_keys.openai_base_url, fresh.api_keys.openai_base_url)))
    {
        if (switcher.openai_provider) |p| {
            p.deinit();
            allocator.destroy(p);
        }
        switcher.openai_provider = null;
    }
    if (switcher.claude_provider != null and
        (differs(old.api_keys.anthropic, fresh.api_keys.anthropic) or
            differs(old.api_keys.anthropic_base_url, fresh.api_keys.anthropic_base_url)))
    {
        if (switcher.claude_provider) |p| {
            p.deinit();
            allocator.destroy(p);
        }
        switcher.claude_provider = null;
    }
    if (switcher.ollama_provider != null and
        !std.mem.eql(u8, old.api_keys.ollama_host, fresh.api_keys.ollama_host))
    {
        if (switcher.ollama_provider) |p| {
            p.deinit();
            allocator.destroy(p);
        }
        switcher.ollama_provider = null;
    }
}
