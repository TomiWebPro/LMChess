/// Shared UI-layer models and Riverpod providers: the agent catalog and the
/// named-route constants.
///
/// These are deliberately lightweight, codegen-free stores (plain
/// [ChangeNotifier]s behind `ChangeNotifierProvider`s) so the UI compiles
/// standalone. They mirror the domain layer's vocabulary — when the backend
/// modules land, replace the bodies with adapters instead of changing the
/// screens:
///
/// * [AgentConfig]/[AgentListStore]/[agentListProvider] — configured agents.
/// * [ArenaRoutes] — the app route table constants.
///
/// NOTE: the former [EventStore]/[eventStoreProvider] and
/// `OrchestratorStore`/`orchestratorProvider` UI shadows were removed — they
/// had zero screen consumers (the real event store is
/// `stats/event_log.dart`'s `EventStore`, surfaced through
/// `backend_bridge.dart`'s telemetry singletons). Keeping unused mutable
/// providers invites accidental drift, so the surface is intentionally the
/// agent catalog plus route constants only.
///
/// Declared here (rather than `app.dart`) so screens can consume providers
/// without import cycles; `app.dart` re-exports them as the app's provider
/// surface.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../diagnostics/app_log.dart';
import '../storage/repository.dart';

/// Named routes for the app shell and deep links.
class ArenaRoutes {
  /// Home dashboard (retired; kept for deep-link compatibility).
  static const String home = '/';

  /// Unified game room (configurable human/agent/stockfish seats).
  static const String game = '/game';

  /// Agent configuration.
  static const String agents = '/agents';

  /// Human vs AI (alias of [game]).
  static const String play = '/play';

  /// AI vs AI watch room (alias of [game]).
  static const String watch = '/watch';

  /// Tournament arena.
  static const String arena = '/arena';

  /// Statistics dashboards.
  static const String stats = '/stats';

  /// Game review.
  static const String review = '/review';

  /// Theme + app settings.
  static const String settings = '/settings';
}

/// Configuration of one LLM (or human-proxy) agent.
///
/// Mirrors the agent-setup form fields; the orchestrator backend is expected
/// to accept the same shape when wiring up real play.
class AgentConfig {
  /// Creates an agent config.
  AgentConfig({
    required this.id,
    required this.name,
    required this.provider,
    required this.model,
    this.baseUrl,
    this.temperature = 0.7,
    this.maxTokens = 1024,
    this.systemPrompt = '',
    this.userPromptTemplate = '',
    this.apiKeyRef,
    this.stockfishElo = 1500,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  /// Stable id (uuid in practice, editable in demos).
  final String id;

  /// Display name.
  String name;

  /// Provider key (`'openai'`, `'anthropic'`, `'gemini'`, `'custom'`, ...).
  String provider;

  /// Model id (`'gpt-4o'`, ...).
  String model;

  /// Optional API endpoint override.
  final String? baseUrl;

  /// Sampling temperature 0..2.
  double temperature;

  /// Max completion tokens.
  int maxTokens;

  /// System prompt.
  String systemPrompt;

  /// User-prompt template (`{fen}` / `{moves}` placeholders).
  String userPromptTemplate;

  /// Opaque secure-storage reference for this agent's API key (never the key
  /// itself). `null` means "no key stored" (local Ollama / mock / demo).
  /// The secret lives in `SecureKeyStore` under this ref; the catalog only
  /// ever persists the ref.
  String? apiKeyRef;

  /// Creation timestamp.
  final DateTime createdAt;

  /// Stockfish playing strength (UCI_Elo). Only meaningful when
  /// [provider] is `'stockfish'`.
  int stockfishElo;

  /// One-line `provider/model` summary for cards and dropdowns.
  String get summary => provider == 'stockfish'
      ? 'Stockfish · Elo $stockfishElo'
      : '$provider/$model';

  Map<String, Object?> toJson() => {
    'name': name,
    'provider': provider,
    'model': model,
    if (baseUrl != null) 'baseUrl': baseUrl,
    'temperature': temperature,
    'maxTokens': maxTokens,
    'systemPrompt': systemPrompt,
    'userPromptTemplate': userPromptTemplate,
    if (apiKeyRef != null) 'apiKeyRef': apiKeyRef,
    'stockfishElo': stockfishElo,
    'createdAt': createdAt.toIso8601String(),
  };

  factory AgentConfig.fromJson(String id, Map<String, Object?> json) {
    String? string(String name) => switch (json[name]) {
      final String value => value,
      _ => null,
    };
    num? number(String name) => switch (json[name]) {
      final num value when value.isFinite => value,
      _ => null,
    };
    return AgentConfig(
      id: id,
      name: string('name') ?? id,
      provider: string('provider') ?? string('providerId') ?? 'demo',
      model: string('model') ?? '',
      baseUrl: string('baseUrl'),
      temperature: number('temperature')?.toDouble() ?? 0.7,
      maxTokens: number('maxTokens')?.toInt() ?? 1024,
      systemPrompt: string('systemPrompt') ?? '',
      userPromptTemplate:
          string('userPromptTemplate') ?? string('customInstructions') ?? '',
      apiKeyRef: string('apiKeyRef'),
      stockfishElo: number('stockfishElo')?.toInt() ?? 1500,
      createdAt: DateTime.tryParse(string('createdAt') ?? ''),
    );
  }

  /// Copies with selective overrides.
  AgentConfig copyWith({
    String? name,
    String? provider,
    String? model,
    String? baseUrl,
    double? temperature,
    int? maxTokens,
    String? systemPrompt,
    String? userPromptTemplate,
    String? apiKeyRef,
    int? stockfishElo,
  }) {
    return AgentConfig(
      id: id,
      name: name ?? this.name,
      provider: provider ?? this.provider,
      model: model ?? this.model,
      baseUrl: baseUrl ?? this.baseUrl,
      temperature: temperature ?? this.temperature,
      maxTokens: maxTokens ?? this.maxTokens,
      systemPrompt: systemPrompt ?? this.systemPrompt,
      userPromptTemplate: userPromptTemplate ?? this.userPromptTemplate,
      apiKeyRef: apiKeyRef ?? this.apiKeyRef,
      stockfishElo: stockfishElo ?? this.stockfishElo,
      createdAt: createdAt,
    );
  }

  /// Validates the config, returning human-readable problems (empty = ok).
  List<String> validate() {
    final problems = <String>[];
    if (name.trim().isEmpty) problems.add('Name is required.');
    if (provider.trim().isEmpty) problems.add('Provider is required.');
    if (model.trim().isEmpty && provider.trim().toLowerCase() != 'stockfish') {
      problems.add('Model is required.');
    }
    if (temperature < 0 || temperature > 2) {
      problems.add('Temperature must be within 0..2.');
    }
    if (maxTokens <= 0) problems.add('Max tokens must be positive.');
    if (provider.trim().toLowerCase() == 'stockfish' &&
        (stockfishElo < 400 || stockfishElo > 3600)) {
      problems.add('Stockfish Elo must be within 400..3600.');
    }
    return problems;
  }
}

/// Live agent catalog with optional local persistence.
class AgentListStore extends ChangeNotifier {
  /// Creates the store, seeding two demo agents when [seedDemos] is true.
  AgentListStore({bool seedDemos = true, Future<AppRepository>? repository}) {
    if (seedDemos) {
      _agents.addAll(<AgentConfig>[
        AgentConfig(
          id: 'demo-white',
          name: 'Demo White',
          provider: 'demo',
          model: 'demo-1',
          systemPrompt: 'Prefer classical openings.',
        ),
        AgentConfig(
          id: 'demo-black',
          name: 'Demo Black',
          provider: 'demo',
          model: 'demo-1',
          systemPrompt: 'Prefer counterplay.',
        ),
      ]);
    }
    if (repository != null) {
      isLoading = true;
      _ready = _restore(repository);
    }
  }

  final List<AgentConfig> _agents = <AgentConfig>[];
  static const _demoIds = {'demo-white', 'demo-black'};
  Future<void>? _ready;
  AppRepository? _repository;
  bool _disposed = false;
  bool isLoading = false;
  bool storageUnavailable = false;

  Future<void> _restore(Future<AppRepository> opening) async {
    try {
      final repository = await opening;
      final saved = await repository.listAgents();
      if (_disposed) return;
      for (final entry in saved.entries) {
        _agents.removeWhere((agent) => agent.id == entry.key);
        if (entry.value['deleted'] != true) {
          final agent = AgentConfig.fromJson(entry.key, entry.value);
          // Normalize only the original bundled prompts in saved demo agents.
          final prompt = switch ((agent.id, agent.systemPrompt)) {
            ('demo-white', 'You play White. Prefer classical openings.') =>
              'Prefer classical openings.',
            ('demo-black', 'You play Black. Prefer counterplay.') =>
              'Prefer counterplay.',
            _ => agent.systemPrompt,
          };
          _agents.add(agent.copyWith(systemPrompt: prompt));
        }
      }
      _repository = repository;
    } catch (error, stackTrace) {
      storageUnavailable = true;
      AppLog.current.warning(
        'Could not load saved agents',
        tag: 'agents',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      isLoading = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> saveAgent(AgentConfig agent) async {
    await _ready;
    if (storageUnavailable) throw StateError('Agent storage unavailable');
    await _repository?.saveAgent(agent.id, agent.toJson());
    if (!_disposed) upsertAgent(agent);
  }

  Future<void> deleteAgent(String id) async {
    await _ready;
    if (storageUnavailable) throw StateError('Agent storage unavailable');
    if (_demoIds.contains(id)) {
      await _repository?.saveAgent(id, {'deleted': true});
    } else {
      await _repository?.deleteAgent(id);
    }
    if (!_disposed) removeAgent(id);
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// All agents, unmodifiable.
  List<AgentConfig> get agents => List<AgentConfig>.unmodifiable(_agents);

  /// Looks up an agent by [id], or `null` when unknown.
  AgentConfig? byId(String? id) {
    if (id == null) return null;
    for (final a in _agents) {
      if (a.id == id) return a;
    }
    return null;
  }

  /// Inserts or replaces [agent] by id.
  void upsertAgent(AgentConfig agent) {
    final index = _agents.indexWhere((a) => a.id == agent.id);
    if (index < 0) {
      _agents.add(agent);
    } else {
      _agents[index] = agent;
    }
    notifyListeners();
  }

  /// Removes the agent with [id]. Returns `true` when something was removed.
  bool removeAgent(String id) {
    final index = _agents.indexWhere((a) => a.id == id);
    if (index < 0) return false;
    _agents.removeAt(index);
    notifyListeners();
    return true;
  }
}

/// Provider for the shared [AgentListStore].
final ChangeNotifierProvider<AgentListStore> agentListProvider =
    ChangeNotifierProvider<AgentListStore>((ref) => AgentListStore());
