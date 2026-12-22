# Migrating to 3.0

3.0 exposes the API of the [Java](https://github.com/absmartly/java-sdk) and [JavaScript](https://github.com/absmartly/javascript-sdk) SDKs. Members with no counterpart in either are removed. Code that uses only the APIs in the README needs no change for this.

See the [changelog](CHANGELOG.md) for the behaviour changes in 3.0, switchback experiments among them.

## Creating a context

| 2.x | 3.0 |
| --- | --- |
| `Context(clock, config, ...)` | `Context.create(clock, config, ...)`, or `ABSmartly.createContext` / `createContextWith` |
| `Context.create(..., application: ..., environment: ...)`: these two parameters | `ABSmartly.createContext` or `createContextWith`, which take them from `ClientConfig` |
| `class MyContext extends Context` | Not supported. Implement `Context` for a test fake, or a wrapper that forwards to a context. Give the Flutter widgets the context the SDK created: for a class of your own, `TreatmentBuilder` receives only the variables whose key no other experiment defines |
| `class MyContext implements Context` | Still supported. Remove the members listed below |

## `Context` methods

| Removed | Use instead |
| --- | --- |
| `queueExposure(getAssignment(name))` | `getTreatment(name)`, or `getVariableValue(key, defaultValue)` |
| `getAssignment(name)` | `getTreatment(name)` to expose, `peekTreatment(name)` not to |
| `getVariableAssignment(key)` | `getVariableValue(key, defaultValue)` or `peekVariableValue(key, defaultValue)` |
| `getExperiment(name)` | `getData().experiments` for the definition. To force a variant: `setOverride` or `setCustomAssignment` |
| `getVariableExperiments(key)` | `getVariableKeys()[key]`, the experiment names |
| `setData(data)` | `ABSmartly.createContextWith(config, data)`, or `refresh()` with a `ContextDataProvider` that returns the data |
| `setDataFailed(error)` | None. A context fails when its `ContextDataProvider` does; read `isFailed()` and `readyError()` |
| `flush()` | `publish()` |
| `checkReady(...)`, `checkNotClosed()` | `isReady()`, `isClosed()`, `isClosing()` |
| `setTimeout()`, `clearTimeout()` | None on an existing context. `ContextConfig.setPublishDelay` sets the delay when the context is created, and `publish()` sends at once |
| `setRefreshTimer()`, `clearRefreshTimer()` | None on an existing context. `ContextConfig.setRefreshInterval` sets the interval when the context is created, and `refresh()` refreshes at once |
| `logEvent(...)`, `logError(...)` | A `ContextEventLogger` receives the events |
| `getUnitHash(...)`, `getVariantAssigner(...)`, `experimentMatches(...)` | None. They are steps of an assignment |

## `Context` fields

| Removed | Use instead |
| --- | --- |
| `units_` | `getUnit`, `getUnits`, `getUnitValue`, `getUnitValues`, `setUnit`, `setUnits` |
| `attributes_` | `getAttribute`, `getAttributes`, `setAttribute`, `setAttributes` |
| `overrides_` | `getOverride`, `setOverride`, `setOverrides` |
| `cassignments_` | `getCustomAssignment`, `setCustomAssignment`, `setCustomAssignments` |
| `data_`, `index_` | `getData()` |
| `indexVariables_` | `getVariableKeys()` |
| `pendingCount_` | `getPendingCount()` |
| `failed_`, `closed_`, `closing_` | `isFailed()`, `isClosed()`, `isClosing()` |
| `readyFuture_`, `closingFuture_`, `refreshFuture_` | The futures `waitUntilReady()`, `close()` and `refresh()` return |
| `clock_`, `eventHandler_`, `dataProvider_`, `variableParser_`, `audienceMatcher_`, `eventLogger_`, `publishDelay_`, `refreshInterval_` | Set them when creating the context |
| `exposures_`, `achievements_` | The `PublishEvent` a `ContextPublisher` receives, or a `ContextEventLogger` |
| `assignmentCache_`, `hashedUnits_`, `assigners_`, `refreshing_`, `timeout_`, `refreshTimer_` | None. They are internal state |

The classes `Assignment` and `ExperimentVariables` are no longer exported. Read a variant with `getTreatment` and its variables with `getVariableValue`; in Flutter, `TreatmentBuilder` gives both.

## Configuration and client classes

| Removed | Use instead |
| --- | --- |
| `ABSmartly`: `client_`, `contextDataProvider_`, `contextEventHandler_`, `contextEventLogger_`, `variableParser_`, `audienceDeserializer_` | The setters and getters of `ABSmartlyConfig` |
| `ABSmartlyConfig` of `package:absmartly_sdk/ab_smartly_config.dart`: `client_`, `contextDataProvider_`, `contextEventHandler_`, `variableParser_`, `audienceDeserializer_` | Its getters and setters |
| `ClientConfig`: `endpoint_`, `apiKey_`, `environment_`, `application_`, `deserializer_`, `serializer_` | Its getters and setters |
| `Client`: `url_`, `query_`, `headers_`, `httpClient_`, `deserializer_`, `serializer_`, `applicationVersionHeader` | `ClientConfig`. An `HTTPClient` receives the URL, query and headers of each request |
| `ContextConfig`: `units_`, `attributes_`, `overrides_`, `cassigmnents_`, `publishDelay`, `refreshInterval`, `logger_` | Its getters and setters |
| `DefaultHTTPClientConfig`: `connectTimeout_`, `connectionKeepAlive_`, `connectionRequestTimeout_`, `maxRetries_`, `retryInterval_`, `httpVersionPolicy_` | Its getters and setters |
| `DefaultContextDataProvider.client_`, `DefaultContextPublisher.client_` | Keep the `Client` you pass in |
| `DefaultHTTPClient`: `client`, `maxRetries`, `retryInterval`, `makeRequest`, `parseHttpResponse`; `minRetryInterval` | `DefaultHTTPClientConfig`, and `get`, `put` and `post` |
| `DefaultHTTPClient(config, httpClient: ...)` and `.create(config, httpClient: ...)`: the `httpClient` parameter | Implement `HTTPClient` and pass it to `Client.create` |
| `DefaultResponse` | Implement `Response` |

## Deep imports of `absmartly_sdk`

| Removed | Use instead |
| --- | --- |
| `package:absmartly_sdk/executor.dart` (`Executor`) | None. The SDK never used it |
| `package:absmartly_sdk/generated/assets.dart` | None. It was empty |
| `AudienceMatcher`: `deserializer_`, `jsonExpr_`; `Result.result` | `evaluate(...)` and `Result.get()` |
| `AudienceMatcher(deserializer, jsonExpr: ...)`: the `jsonExpr` parameter | `AudienceMatcher(deserializer)`, which evaluates with the SDK's `JsonExpr` |
| `Hashing.threadBuffer` | `Hashing.hashUnit` |
| `Murmur3_32`: `fmix32`, `imul32`, `rotl32`, `scramble32` | `Murmur3_32.digest` |
| `VariantAssigner`: `normalizer`, `probability`, `threadBuffer`, `unitHash_` | `assign` and `chooseVariant` |
| `Clock.utc_`, `FixedClock.mills` | `Clock.systemUTC()`, `Clock.fixed(millis)` and `millis()` |
| `JsonExpr.operators`; `ExprEvaluator`: `formatter`, `operators`, `vars` | `evaluateExpr`, `evaluateBooleanExpr` and `evaluate` |

Every other 2.x import path still resolves, the `jsonexpr/operators/*_then_*` ones included.
