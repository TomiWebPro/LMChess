/// [AgentSetupScreen]: create/edit form for one [AgentConfig].
///
/// Fields: display name, provider dropdown, model id, temperature slider,
/// max tokens, system prompt, user-prompt template (`{fen}`/`{moves}`) and a
/// **write-only API-key field**.
///
/// Validation runs through the single [AgentConfig.validate] path (no
/// duplicated per-field rules); saving upserts into [agentListProvider] and
/// pops back (create and edit behave the same).
///
/// **API keys**: the secret is written to [SecureKeyStore] under an opaque
/// [AgentConfig.apiKeyRef] and is never displayed again, logged, or stored in
/// the catalog. A masked "stored" indicator + a Clear action call
/// [SecureKeyStore.deleteApiKey]. A failed Clear (secure-store delete error)
/// keeps the stored indicator and surfaces a SnackBar, mirroring the save
/// path — the UI never claims "no key stored" while a secret still exists in
/// the store. A secure-store READ failure in the stored-key presence check is
/// never silent either: the indicator degrades to "no key stored" but the
/// failure is surfaced via a `dart:developer` log (name `agent-setup`),
/// mirroring the §11.25 `resolveApiKey` read-failure contract, so operators
/// can distinguish "no key" (quiet) from "store failed" (logged). **Test
/// connection** resolves the key (including a just-typed, not-yet-saved one)
/// and probes the real provider endpoint via [testAgentConnection] — no
/// simulated latency. A throwing probe is likewise logged (never silent),
/// while the banner still reports the generic failure.
///
/// Construct with [agentId] to edit, or `null` to create (a uuid is minted
/// on save). Pass [keyStore] to inject a deterministic store in tests
/// (defaults to the platform-backed [SecureKeyStore]).
library;

import '../../diagnostics/app_log.dart';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../agent/agent_config.dart' show validateBaseUrl;
import '../../storage/secure_key_store.dart';
import '../backend/agent_providers.dart';
import '../providers/backend_providers.dart';
import '../ui_models.dart';

/// Supported provider keys for the setup form dropdown.
const List<String> kAgentProviders = <String>[
  'openai',
  'anthropic',
  'opencode-go',
  'gemini',
  'openrouter',
  'ollama',
  'custom',
  'stockfish',
  'demo',
];

String agentProviderLabel(String provider) => switch (provider) {
  'openai' => 'OpenAI (ChatGPT models)',
  'anthropic' => 'Anthropic (Claude)',
  'opencode-go' => 'OpenCode Go',
  'gemini' => 'Google Gemini',
  'openrouter' => 'OpenRouter',
  'ollama' => 'Ollama',
  'custom' => 'Custom · OpenAI-compatible',
  'stockfish' => kIsWeb ? 'Pawn (Stockfish fallback)' : 'Stockfish',
  'demo' || 'mock' => 'Offline demo',
  _ => provider,
};

/// Create/edit form for one agent configuration.
class AgentSetupScreen extends ConsumerStatefulWidget {
  /// Creates the setup screen; [agentId] `null` means "create new".
  const AgentSetupScreen({super.key, this.agentId, this.keyStore});

  /// Id of the agent to edit, or `null` to create one.
  final String? agentId;

  /// Injectable secure-key-store seam. `null` resolves to the platform
  /// [SecureKeyStore]; tests override it with a deterministic fake so a
  /// store failure can be exercised without a platform secure backend.
  final SecureKeyStore? keyStore;

  @override
  ConsumerState<AgentSetupScreen> createState() => _AgentSetupScreenState();
}

class _AgentSetupScreenState extends ConsumerState<AgentSetupScreen> {
  /// Secure-storage handle: the injected seam, or the platform-backed
  /// [SecureKeyStore] (`const`-constructible).
  late final SecureKeyStore _keyStore;

  late final TextEditingController _name;
  late final TextEditingController _model;
  late final TextEditingController _endpoint;
  late final TextEditingController _maxTokens;
  late final TextEditingController _system;
  late final TextEditingController _userTemplate;

  /// Write-only API-key entry (never echoed back after a save).
  late final TextEditingController _apiKey;

  /// Opaque secure-storage ref currently associated with the agent.
  String? _apiKeyRef;

  /// Whether a secret exists in secure storage for [_apiKeyRef].
  bool _hasStoredKey = false;

  late String _provider;
  late double _temperature;
  AgentConfig? _original;

  /// Stockfish playing strength, edited only when [_provider] is stockfish.
  late double _stockfishElo;

  /// Test-connection state: `true` while probing.
  bool _testing = false;

  /// Human-readable test-connection outcome shown in the banner.
  String? _testResult;

  /// Whether the last test succeeded (drives banner color).
  bool _testOk = false;

  /// Whether a save is in flight. Guards the Save/Create button so a
  /// double-tap cannot pass the async secure-storage await twice and pop two
  /// routes (or mint two key refs).
  bool _saving = false;

  /// Resolved connection tester (§10.4 seam): captures once at init so every
  /// test-connection uses the same injectable function.
  late final ConnectionTester _tester;

  @override
  void initState() {
    super.initState();
    _keyStore = widget.keyStore ?? const SecureKeyStore();
    _tester = ref.read(connectionTesterProvider);
    final existing = ref.read(agentListProvider).byId(widget.agentId);
    _original = existing;
    final provider = existing?.provider;
    _provider = provider == 'mock'
        ? 'demo'
        : kAgentProviders.contains(provider)
        ? provider!
        : kAgentProviders.first;
    _name = TextEditingController(text: existing?.name ?? '');
    _model = TextEditingController(text: existing?.model ?? '');
    _endpoint = TextEditingController(
      text: existing?.baseUrl ?? defaultAgentEndpoint(_provider) ?? '',
    );
    _maxTokens = TextEditingController(text: '${existing?.maxTokens ?? 1024}');
    _system = TextEditingController(text: existing?.systemPrompt ?? '');
    _userTemplate = TextEditingController(
      text: existing?.userPromptTemplate ?? '',
    );
    _apiKey = TextEditingController();
    _apiKeyRef = existing?.apiKeyRef;
    _temperature = (existing?.temperature ?? 0.7).clamp(0, 2);
    _stockfishElo = (existing?.stockfishElo ?? 1500).toDouble().clamp(
      400,
      3600,
    );
    _loadKeyPresence();
  }

  @override
  void dispose() {
    _name.dispose();
    _model.dispose();
    _endpoint.dispose();
    _maxTokens.dispose();
    _system.dispose();
    _userTemplate.dispose();
    _apiKey.dispose();
    super.dispose();
  }

  /// Checks (best-effort) whether a secret is already stored for the ref.
  ///
  /// A secure-store read failure degrades to "no key stored" (the widget
  /// cannot render a store-failed state without a layout change) but is
  /// never silent: it is logged via `dart:developer` (name `agent-setup`)
  /// so "no key" and "store failed" are distinguishable by operators.
  Future<void> _loadKeyPresence() async {
    final ref0 = _apiKeyRef;
    if (ref0 == null || ref0.isEmpty) return;
    var has = false;
    try {
      has = (await _keyStore.readApiKey(ref0))?.isNotEmpty ?? false;
    } catch (error, stackTrace) {
      // No secure backend (e.g. widget tests) → treat as none, but log the
      // read failure instead of swallowing it silently (§11.25 standard).
      has = false;
      AppLog.current.warning(
        'loadKeyPresence: secure-store read failed for ref "$ref0" — '
        'treating the stored-key indicator as absent (no key indicated)',
        tag: 'agent-setup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!mounted) return;
    setState(() => _hasStoredKey = has);
  }

  bool get _stockfish => _provider == 'stockfish';
  bool get _demo => _provider == 'demo';
  bool get _usesApi => !_stockfish && !_demo;

  String? get _baseUrl => _usesApi
      ? normalizeAgentEndpoint(_provider, _endpoint.text) ??
            defaultAgentEndpoint(_provider)
      : null;

  bool get _canUseStoredKey {
    final original = _original;
    if (!_usesApi || original == null || original.provider != _provider) {
      return false;
    }
    final originalEndpoint =
        normalizeAgentEndpoint(_provider, original.baseUrl) ??
        defaultAgentEndpoint(_provider);
    return originalEndpoint == _baseUrl;
  }

  void _selectProvider(String? provider) {
    if (provider == null || provider == _provider) return;
    setState(() {
      _provider = provider;
      final original = _original?.provider == provider ? _original : null;
      _model.text = original?.model ?? (provider == 'demo' ? 'demo-1' : '');
      _endpoint.text =
          original?.baseUrl ?? defaultAgentEndpoint(provider) ?? '';
      _apiKey.clear();
      _problems = const [];
      _testResult = null;
    });
  }

  List<String> _problems = const [];

  /// Builds the config from the visible fields.
  AgentConfig _formConfig({String? apiKeyRef}) {
    final model = _model.text.trim();
    return AgentConfig(
      id: widget.agentId ?? const Uuid().v4(),
      name: _name.text.trim(),
      provider: _provider,
      model: _stockfish
          ? 'stockfish'
          : _demo
          ? 'demo-1'
          : _provider == 'opencode-go'
          ? model.replaceFirst(RegExp(r'^opencode-go/'), '')
          : model,
      baseUrl: _baseUrl,
      temperature: _usesApi ? _temperature : 0.7,
      maxTokens: _usesApi ? (int.tryParse(_maxTokens.text.trim()) ?? 0) : 1024,
      systemPrompt: _stockfish ? '' : _system.text,
      userPromptTemplate: _stockfish ? '' : _userTemplate.text,
      apiKeyRef: apiKeyRef,
      stockfishElo: _stockfishElo.round(),
      createdAt: _original?.createdAt,
    );
  }

  String get _providerDetails => switch (_provider) {
    'openai' => 'Use an OpenAI API key and a model that supports Chat Completions and tools.',
    'anthropic' =>
      'Use a Claude API key and a model ID from the Claude Console.',
    'opencode-go' =>
      'Use a Go API key and a model ID. Go is designed for coding agents and may reject chess traffic.'
          '${kIsWeb ? ' Direct Go requests also require a desktop build.' : ''}',
    'gemini' =>
      'Use a Gemini API key and a model that supports function calling.',
    'openrouter' => 'Use the provider/model ID shown in OpenRouter.',
    'ollama' =>
      'Use the name of a tool-capable model installed on your Ollama server.',
    'custom' =>
      'Use an endpoint that supports streaming Chat Completions with tools.',
    'stockfish' =>
      kIsWeb
          ? 'Pawn plays locally in your browser when you select Stockfish. It uses a fixed model strength.'
          : 'Use the local Stockfish engine with a target playing strength.',
    _ => 'Play against a built-in demo agent.',
  };

  String? get _modelExample => switch (_provider) {
    'openai' => 'gpt-4o',
    'anthropic' => 'claude-sonnet-4-5',
    'opencode-go' => 'kimi-k3',
    'openrouter' => 'openai/gpt-4o',
    _ => null,
  };

  void _refreshFeedback(String _) {
    if (_testResult == null && _problems.isEmpty) return;
    setState(() {
      _testResult = null;
      _problems = const [];
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isEdit = widget.agentId != null;
    final busy = _saving || _testing;
    final actions = _formActions(theme, isEdit: isEdit, busy: busy);
    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final pinActions = constraints.maxWidth < 860;
          return Column(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1120),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            isEdit ? 'Edit agent' : 'New agent',
                            style: theme.textTheme.headlineSmall,
                          ),
                          const SizedBox(height: 16),
                          AbsorbPointer(
                            absorbing: busy,
                            child: LayoutBuilder(
                              builder: (context, area) {
                                final connection = _connectionCard(theme);
                                final behavior =
                                    _usesApi || (_stockfish && !kIsWeb)
                                    ? _behaviorCard(theme)
                                    : null;
                                if (behavior == null) return connection;
                                if (area.maxWidth >= 820) {
                                  return Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(flex: 5, child: connection),
                                      const SizedBox(width: 16),
                                      Expanded(flex: 4, child: behavior),
                                    ],
                                  );
                                }
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    connection,
                                    const SizedBox(height: 12),
                                    behavior,
                                  ],
                                );
                              },
                            ),
                          ),
                          if (!pinActions) ...[
                            const SizedBox(height: 16),
                            actions,
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (pinActions) ...[
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
                  child: actions,
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _formActions(
    ThemeData theme, {
    required bool isEdit,
    required bool busy,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_testResult != null || _problems.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Semantics(
              liveRegion: true,
              child: Text(
                _problems.isNotEmpty ? _problems.join(' ') : _testResult!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: _problems.isEmpty && _testOk
                      ? theme.colorScheme.primary
                      : theme.colorScheme.error,
                ),
              ),
            ),
          ),
        OverflowBar(
          alignment: MainAxisAlignment.end,
          spacing: 10,
          overflowSpacing: 4,
          children: [
            OutlinedButton.icon(
              onPressed: busy ? null : _testConnection,
              icon: _testing
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _stockfish
                          ? Icons.memory_outlined
                          : Icons.wifi_tethering_outlined,
                    ),
              label: Text(_stockfish ? 'Check engine' : 'Test connection'),
            ),
            FilledButton.icon(
              onPressed: busy ? null : _save,
              icon: const Icon(Icons.save_outlined),
              label: Text(isEdit ? 'Save' : 'Create'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _connectionCard(ThemeData theme) {
    return _card(theme, _usesApi ? 'Connection' : 'Agent', [
      TextFormField(
        controller: _name,
        decoration: const InputDecoration(labelText: 'Display name'),
        onChanged: _refreshFeedback,
      ),
      DropdownButtonFormField<String>(
        initialValue: _provider,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Provider'),
        items: [
          for (final provider in kAgentProviders)
            DropdownMenuItem(
              value: provider,
              child: Text(
                agentProviderLabel(provider),
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: _selectProvider,
      ),
      Text(_providerDetails, style: theme.textTheme.bodySmall),
      if (_usesApi) ...[
        TextFormField(
          key: const ValueKey('agent-api-endpoint'),
          controller: _endpoint,
          keyboardType: TextInputType.url,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => setState(() {
            _testResult = null;
            _problems = const [];
          }),
          decoration: InputDecoration(
            labelText: 'API endpoint',
            hintText: 'https://your-provider.example/v1',
            suffixIcon: _provider == 'custom'
                ? null
                : IconButton(
                    tooltip: 'Restore default endpoint',
                    onPressed: () {
                      _endpoint.text = defaultAgentEndpoint(_provider) ?? '';
                      setState(() {
                        _testResult = null;
                        _problems = const [];
                      });
                    },
                    icon: const Icon(Icons.restart_alt),
                  ),
          ),
        ),
        TextFormField(
          key: const ValueKey('agent-model-id'),
          controller: _model,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: _refreshFeedback,
          decoration: InputDecoration(
            labelText: 'Model ID',
            floatingLabelBehavior: FloatingLabelBehavior.always,
            hintText: _modelExample,
          ),
        ),
        _buildKeySection(theme),
      ],
    ]);
  }

  Widget _behaviorCard(ThemeData theme) {
    if (_stockfish) {
      return _card(theme, 'Playing strength', [
        Text('Stockfish Elo ${_stockfishElo.round()}'),
        Slider(
          value: _stockfishElo,
          min: 400,
          max: 3600,
          divisions: 32,
          label: '${_stockfishElo.round()}',
          onChanged: (value) => setState(() => _stockfishElo = value),
        ),
      ]);
    }
    return _card(theme, 'Model behavior', [
      Text('Temperature ${_temperature.toStringAsFixed(2)}'),
      Slider(
        value: _temperature,
        min: 0,
        max: 2,
        divisions: 40,
        label: _temperature.toStringAsFixed(2),
        onChanged: (value) => setState(() => _temperature = value),
      ),
      TextFormField(
        controller: _maxTokens,
        decoration: const InputDecoration(
          labelText: 'Max tokens',
          helperText: 'Output budget per move',
        ),
        keyboardType: TextInputType.number,
        onChanged: _refreshFeedback,
      ),
      TextFormField(
        controller: _system,
        decoration: const InputDecoration(
          labelText: 'System prompt',
          hintText: 'Play positionally and trade into favorable endgames.',
        ),
        minLines: 3,
        maxLines: 6,
      ),
      TextFormField(
        controller: _userTemplate,
        decoration: const InputDecoration(
          labelText: 'Additional instructions',
          hintText:
              'Prefer active pieces when several moves are equally strong.',
        ),
        minLines: 2,
        maxLines: 5,
      ),
    ]);
  }

  Widget _card(ThemeData theme, String title, List<Widget> children) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: theme.textTheme.titleMedium),
            for (final child in children) ...[
              const SizedBox(height: 12),
              child,
            ],
          ],
        ),
      ),
    );
  }

  /// Write-only API-key field + masked "stored" indicator and Clear action.
  ///
  /// The raw secret is never rendered back: only a boolean "stored" state is
  /// shown. Entering a value replaces the stored secret on save; Clear
  /// deletes it immediately.
  Widget _buildKeySection(ThemeData theme) {
    final stored = _canUseStoredKey && _hasStoredKey;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // No extra Semantics(textField: true) wrapper: TextField/EditableText
        // already publishes a text-field node with this label, and nesting a
        // second one produced an ambiguous double text-field node in the
        // accessibility tree.
        TextField(
          controller: _apiKey,
          key: const ValueKey('agent-api-key'),
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          onChanged: _refreshFeedback,
          decoration: InputDecoration(
            labelText: 'API key',
            hintText: stored ? 'Saved key' : null,
            suffixIcon: stored
                ? IconButton(
                    tooltip: 'Clear stored key',
                    onPressed: _testing ? null : _clearApiKey,
                    icon: const Icon(Icons.delete_outline),
                  )
                : null,
          ),
        ),
        const SizedBox(height: 4),
        Row(
          children: <Widget>[
            Icon(
              stored ? Icons.lock_outline : Icons.lock_open_outlined,
              size: 16,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                stored
                    ? 'A key is stored securely. Leave blank to keep it.'
                    : _hasStoredKey
                    ? 'Enter a key for this endpoint. The saved key is tied to the previous endpoint.'
                    : 'Keys are stored on this device. Leave blank for a keyless server.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Builds the config from the form, stores a typed key if present, and
  /// upserts into the catalog. Pops afterwards (create and edit alike).
  Future<void> _save() async {
    if (_saving || _testing) return;
    final config = _formConfig();
    final problems = [...config.validate(), ..._endpointProblems()];
    if (problems.isNotEmpty) {
      setState(() => _problems = problems);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problems.join(' '))));
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final catalog = ref.read(agentListProvider);
    setState(() {
      _saving = true;
      _testResult = null;
      _problems = const [];
    });
    String? newKeyRef;
    try {
      final secret = _usesApi ? _apiKey.text.trim() : '';
      var keyRef = _canUseStoredKey ? _apiKeyRef : null;
      if (secret.isNotEmpty) {
        final replacement = const Uuid().v4();
        try {
          await _keyStore.writeApiKey(replacement, secret);
          newKeyRef = replacement;
          keyRef = replacement;
        } catch (_) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not save the API key to secure storage.'),
            ),
          );
          return;
        }
      }
      final saved = config.copyWith(apiKeyRef: keyRef);
      await catalog.saveAgent(saved);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Saved ${saved.name}')));
      Navigator.maybeOf(context)?.pop();
    } catch (error, stackTrace) {
      AppLog.current.warning(
        'Could not save agent',
        tag: 'agent-setup',
        error: error,
        stackTrace: stackTrace,
      );
      if (newKeyRef != null) {
        try {
          await _keyStore.deleteApiKey(newKeyRef);
        } catch (cleanupError) {
          AppLog.current.warning(
            'Could not remove unused key',
            tag: 'agent-setup',
            error: cleanupError,
          );
        }
      }
      if (mounted) {
        setState(
          () => _problems = ['Could not save this agent on this device.'],
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Deletes the stored secret and clears the local indicator.
  ///
  /// On a secure-store delete failure the local state is NOT cleared: the
  /// indicator keeps showing "stored" and a SnackBar mirrors the save path,
  /// so the UI can never claim the key is gone while the secret still exists
  /// in the store (which would also orphan it on a later save).
  Future<void> _clearApiKey() async {
    final ref0 = _apiKeyRef;
    if (ref0 == null) {
      setState(() {
        _apiKey.clear();
        _apiKeyRef = null;
        _hasStoredKey = false;
        _testResult = null;
      });
      return;
    }
    try {
      await _keyStore.deleteApiKey(ref0);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not clear the stored API key.')),
      );
      return;
    }
    if (!mounted) return;
    setState(() {
      _apiKey.clear();
      _apiKeyRef = null;
      _hasStoredKey = false;
      _testResult = null;
    });
  }

  /// Real connectivity probe: resolves the key and pings the provider
  /// endpoint via the injected [connectionTesterProvider] seam. Never logs
  /// the key.
  Future<void> _testConnection() async {
    if (_testing || _saving) return;
    final problems = _endpointProblems();
    if (problems.isNotEmpty) {
      setState(() => _problems = problems);
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testing = true;
      _testResult = null;
      _problems = const [];
    });
    final probe = _formConfig(apiKeyRef: _canUseStoredKey ? _apiKeyRef : null);
    bool ok;
    try {
      ok = await _tester(
        probe,
        inlineSecret: _usesApi ? _apiKey.text.trim() : null,
      );
    } catch (error, stackTrace) {
      // A throwing probe is logged (never silent) — the user-facing result
      // is the same generic failure banner (the connection-tester seam
      // already logs its own internal transport failures with no secret
      // material, and this log message never includes the key either).
      ok = false;
      AppLog.current.warning(
        'testConnection: connection probe threw for ${probe.provider}/'
        '${probe.model.isEmpty ? '(no model)' : probe.model} — reported '
        'as connection failed',
        tag: 'agent-setup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testOk = ok;
      _testResult = _stockfish
          ? (ok
                ? '${kIsWeb ? 'Pawn' : 'Stockfish'} is available.'
                : '${kIsWeb ? 'Pawn' : 'Stockfish'} is unavailable on this device.')
          : ok
          ? 'Connection OK for ${agentProviderLabel(probe.provider)}.'
          : 'Connection failed. Check the endpoint and API key.'
                '${kIsWeb ? ' In the browser, the endpoint must allow cross-origin requests.' : ''}';
    });
  }

  List<String> _endpointProblems() {
    if (!_usesApi) return const [];
    final url = _baseUrl;
    if (url == null) return const ['Enter an API endpoint.'];
    if (Uri.tryParse(url)?.path.endsWith('/responses') ?? false) {
      return const ['Use the Chat Completions endpoint for this preset.'];
    }
    return validateBaseUrl(url);
  }
}
