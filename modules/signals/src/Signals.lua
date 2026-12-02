local Packages = script.Parent.Parent
local Flags = require(Packages.SignalsFlags)
local SignalsEffectCleanup = Flags.SignalsEffectCleanup
local SetupTimeConfiguration = Flags.SignalsSetupTimeConfiguration
local DefaultScheduler = require(Packages.SignalsScheduler)

local callUserSpace = require(script.Parent.callUserSpace)

export type getter<T> = (scope | false | nil) -> T
export type setter<T> = (update<T>) -> ()
export type update<T> = ((previous: T) -> T) | T
export type equals<T> = (current: T, incoming: T) -> boolean
export type dispose = () -> ()
export type SignalOptions = { flushOnSet: boolean? }
export type EffectOptions = { cleanup: boolean? }
export type work = () -> ()
export type Scheduler = { schedule: (work) -> (), flush: () -> (), batch: (work) -> () }
export type Config = {
	showInternals: boolean?,
	warnScopelessReads: boolean?,
	report: ((string) -> ())?,
}
export type Hooks = {
	onSignalSet: (() -> ())?,
	onSignalNotify: ((number) -> ())?,
	beginComputedEval: (() -> number)?,
	endComputedEval: ((number) -> ())?,
	beginEffectRun: (() -> number)?,
	endEffectRun: ((number, string?) -> ())?,
}

type Constructors = {
	createSignal: <T>((() -> T) | T, equals<T>?, string?, SignalOptions?) -> (getter<T>, setter<T>),
	createComputed: <T>((scope) -> T, (equals<T> | string)?, string?) -> getter<T>,
	createEffect: ((scope) -> ...(() -> ()), ((work) -> ())?, string?, EffectOptions?) -> dispose,
	isCallable: (any) -> boolean,
}

-- The "scope" function is used by a source (signals and computeds) to register itself with
-- an observer (computeds and effects) when the source is read
export type scope = (source) -> observer?

-- The "source" function is used by an observer to:
-- 1. Ask the source to update, then return its latest version
--		() -> number
-- 2. Rettach an observer to the source
--		(observer) -> ()
-- 3. Remove an observer from the source
--		(observer, true) -> ()
type source = (observer?, true?) -> number

-- The "observer" function is used by a source to notify the observer that one of its sources may be stale
type observer = () -> ()

type set<T> = { [T]: true? }
local WeakSetMetatable = table.freeze({ __mode = "k" })
local function createWeakSet<T>(set: set<T>)
	return (setmetatable(set, WeakSetMetatable) :: unknown) :: set<T>
end

local function defaultEquals<T>(current: T, incoming: T)
	return current == incoming
end

-- A table carrying `__call` is callable when its metatable is visible.
-- Protected metatables hide `__call`, so they return false here.
local function isCallable(value: any): boolean
	if type(value) == "function" then
		return true
	end
	if type(value) == "table" then
		local mt = getmetatable(value)
		return type(mt) == "table" and typeof(mt.__call) == "function"
	end
	return false
end

local function handleError(ok: boolean, ...)
	if not ok then
		local err = (...)
		error(err)
	end
end

local function handleScopeValidation<Ts...>(kill: () -> (), ok: boolean, ...: Ts...): Ts...
	kill()
	handleError(ok, ...)
	return ...
end

local function callUserSpaceWithScopeValidation<Ts...>(fn: (scope) -> Ts..., scope: scope): Ts...
	local isAlive = true

	local function wrappedScope(source: source)
		if not isAlive then
			error("attempted to use scope beyond scope's lifetime")
		end
		return scope(source)
	end

	local function kill()
		isAlive = false
	end

	return handleScopeValidation(kill, pcall(callUserSpace, fn, wrappedScope))
end

local validationEnabled = _G.__SIGNALS_VALIDATION_ENABLED__ or _G.__DEV__
local callUserSpaceWithScope = if validationEnabled then callUserSpaceWithScopeValidation else callUserSpace :: never

local function createComputed<T>(computed: (scope) -> T, equals: equals<T>? | string, _debugName: string?): getter<T>
	if type(equals) == "string" then
		equals = nil
	end
	local isInitialized = false
	local isStale = false
	local cachedVersion = 0
	local absoluteVersion = 0

	local value: T
	local sources: set<source>
	local observers: set<observer>

	local isEqual: equals<T> = if type(equals) == "function" then equals else defaultEquals
	local compare: equals<T> = if validationEnabled
		then function(current: T, incoming: T): boolean
			return callUserSpace(isEqual, current, incoming)
		end
		else isEqual

	local function observer()
		if not isStale then
			isStale = true
			for childObserver in observers do
				childObserver()
			end
			table.clear(observers)
		end
	end

	local function scope(parentSource: source)
		sources[parentSource] = true
		return observer
	end

	local evaluate: () -> T = if validationEnabled
		then function(): T
			return callUserSpaceWithScope(computed, scope)
		end
		else function(): T
			return computed(scope)
		end

	local function source(childObserver: observer?, delete: true?)
		if childObserver ~= nil then
			if delete then
				observers[childObserver] = nil
			else
				observers[childObserver] = true
			end
			return 0
		end
		if isStale then
			isStale = false
			local changed = false
			for parentSource in sources do
				local newVersion = parentSource()
				if newVersion > absoluteVersion then
					changed = true
					break
				end
			end
			if changed then
				for parentSource in sources do
					parentSource(observer, true)
				end
				table.clear(sources)
				local newValue = evaluate()
				absoluteVersion = os.clock()
				if not compare(value, newValue) then
					value = newValue
					cachedVersion = absoluteVersion
				end
			else
				for parentSource in sources do
					parentSource(observer)
				end
			end
		end
		return cachedVersion
	end

	local function getter(requestor: scope | false | nil): T
		if not isInitialized then
			isInitialized = true
			observers = createWeakSet({})
			sources = {}
			value = evaluate()
			absoluteVersion = os.clock()
			cachedVersion = absoluteVersion
		end
		source()
		if requestor then
			local childObserver = requestor(source)
			-- A scope may decline to observe, and a nil key would raise here instead
			-- of at the scope that returned it.
			if childObserver ~= nil then
				observers[childObserver] = true
			end
		end
		return value
	end

	return getter
end

local function createConstructors(scheduler: Scheduler): Constructors
	local flush = scheduler.flush
	local schedule = scheduler.schedule

	-- Keep the third position for the optional debug name added by the diagnostics
	-- branch, so the no-flush option has the same position when both land.
	local function createSignal<T>(
		initial: (() -> T) | T,
		equals: equals<T>?,
		_debugName: string?,
		options: SignalOptions?
	): (getter<T>, setter<T>)
		local isInitialized = false
		local version = 0

		local value: T
		local observers: set<observer>

		local isEqual: equals<T> = if type(equals) == "function" then equals else defaultEquals

		local function ensureInitialized()
			if not isInitialized then
				isInitialized = true
				value = if typeof(initial) == "function" then callUserSpace(initial) else initial
				version = os.clock()
				observers = createWeakSet({})
			end
		end

		local function source(childObserver: observer?, delete: true?)
			if childObserver ~= nil then
				if delete then
					observers[childObserver] = nil
				else
					observers[childObserver] = true
				end
				return 0
			else
				return version
			end
		end

		local function connectToScope(requestor: scope | false | nil)
			if requestor then
				local childObserver = requestor(source)
				-- A scope may decline to observe, and a nil key would raise here instead
				-- of at the scope that returned it.
				if childObserver ~= nil then
					observers[childObserver] = true
				end
			end
		end

		local function notifyObservers()
			for childObserver in observers do
				childObserver()
			end
			table.clear(observers)
		end

		local function getter(requestor: scope | false | nil): T
			ensureInitialized()
			connectToScope(requestor)
			return value
		end

		--[[
		Every function reaching a setter is a functional update, called with the
		stored value. To store a function as the value, return it from an updater:
		`set(function() return callback end)`.
	]]
		local function setter(update: update<T>)
			ensureInitialized()
			local newValue = if typeof(update) == "function" then callUserSpace(update, value) else update
			if not callUserSpace(isEqual, value, newValue) then
				value = newValue
				version = os.clock()
				notifyObservers()
				if options == nil or options.flushOnSet ~= false then
					flush()
				end
			end
		end

		return getter, setter
	end

	local function createImmediateEffect(
		effect: (scope) -> (),
		_scheduleWork: ((work) -> ())?,
		onDispose: (() -> ())?
	): dispose
		local isScheduled = false
		local isDisposed = false
		local version = 0

		local sources: set<source> = {}

		local observer: observer

		local function disconnectSources()
			for source in sources do
				source(observer, true)
			end
			table.clear(sources)
		end

		local function dispose()
			isDisposed = true
			if onDispose then
				onDispose()
			end
			disconnectSources()
		end

		local function scope(parentSource: source)
			sources[parentSource] = true
			return observer
		end

		local function processNotification()
			if not isDisposed then
				isScheduled = false
				for parentSource in sources do
					local newVersion = parentSource()
					if newVersion > version then
						disconnectSources()
						callUserSpaceWithScope(effect, scope)
						version = os.clock()
						return
					end
				end
				for parentSource in sources do
					parentSource(observer)
				end
			end
		end

		function observer()
			if not isDisposed then
				if not isScheduled then
					isScheduled = true
					schedule(processNotification)
				end
			end
		end

		callUserSpaceWithScope(effect, scope)
		version = os.clock()

		return dispose
	end
	local function createScheduledEffect(
		effect: (scope) -> (),
		externalScheduler: ((work) -> ())?,
		onDispose: (() -> ())?
	): dispose
		local scheduleWork = assert(externalScheduler, "Signals: external scheduler is required")
		local isScheduled = false
		local isDisposed = false
		local isInitialized = false
		local version = 0
		local sources: set<source> = {}
		local observer: observer
		local function disconnectSources()
			for source in sources do
				source(observer, true)
			end
			table.clear(sources)
		end
		local function scope(parentSource: source)
			sources[parentSource] = true
			return observer
		end
		local function processNotification()
			if isDisposed then
				return
			end
			isScheduled = false
			if not isInitialized then
				callUserSpaceWithScope(effect, scope)
				version = os.clock()
				isInitialized = true
				return
			end
			for parentSource in sources do
				if parentSource() > version then
					disconnectSources()
					callUserSpaceWithScope(effect, scope)
					version = os.clock()
					return
				end
			end
			for parentSource in sources do
				parentSource(observer)
			end
		end
		local function enqueue()
			local returned = false
			local ok, err = xpcall(function()
				scheduleWork(function()
					assert(returned, "Signals: scheduleWork must defer effect work")
					processNotification()
				end)
			end, debug.traceback)
			returned = true
			if not ok then
				isScheduled = false
				error(err, 0)
			end
		end
		observer = function()
			if not isDisposed and not isScheduled then
				isScheduled = true
				enqueue()
			end
		end
		isScheduled = true
		enqueue()
		return function()
			isDisposed = true
			if onDispose then
				onDispose()
			end
			disconnectSources()
		end
	end

	local function createEffect(
		effect: (scope) -> ...(() -> ()),
		scheduleWork: ((work) -> ())?,
		debugName: string?,
		options: EffectOptions?
	): dispose
		local enableCleanup = if options and options.cleanup ~= nil then options.cleanup else SignalsEffectCleanup
		local create: ((scope) -> (), ((work) -> ())?, (() -> ())?) -> dispose = if scheduleWork
			then createScheduledEffect
			else createImmediateEffect
		if not enableCleanup then
			return create(effect, scheduleWork :: (work) -> ())
		end
		local cleanup: (() -> ())? = nil
		local disposed = false
		local function runCleanup()
			local fn = cleanup
			cleanup = nil
			if fn then
				local ok, err = xpcall(fn :: () -> unknown, debug.traceback)
				if not ok then
					warn(`Signals: effect cleanup errored{if debugName then ` in '{debugName}'` else ""}: {err}`)
				end
			end
		end
		return create(
			function(scope)
				if cleanup then
					runCleanup()
				end
				local result = effect(scope)
				if typeof(result) == "function" then
					cleanup = result
					if disposed then
						runCleanup()
					end
				end
			end,
			scheduleWork :: (work) -> (),
			function()
				disposed = true
				if cleanup then
					runCleanup()
				end
			end
		)
	end

	return {
		createSignal = createSignal,
		createComputed = createComputed,
		createEffect = createEffect,

		isCallable = isCallable,
	}
end

local scheduler: Scheduler = if SetupTimeConfiguration
	then DefaultScheduler.capture()
	else {
		schedule = DefaultScheduler.schedule,
		flush = DefaultScheduler.flush,
		batch = DefaultScheduler.batch,
	}
local config: Config = {}
local hooks: Hooks? = nil
local explicitDebug = false
local setupTime = SetupTimeConfiguration
local debugStates: { [any]: any }? = nil
local legacy: typeof(require(script.Parent.Instrumented).new(scheduler, {}))? = nil

local initial = createConstructors(scheduler)
local Signals = {
	createSignal = initial.createSignal,
	createComputed = initial.createComputed,
	createEffect = initial.createEffect,
	isCallable = initial.isCallable,
}

local function instrumented()
	if debugStates == nil then
		debugStates = setmetatable({}, { __mode = "k" }) :: any
	end
	return require(script.Parent.Instrumented).new(scheduler, debugStates :: { [any]: any })
end

local function install(implementation: Constructors)
	Signals.createSignal = implementation.createSignal
	Signals.createComputed = implementation.createComputed
	Signals.createEffect = implementation.createEffect
	Signals.isCallable = implementation.isCallable
end

local function selectImplementation()
	if explicitDebug or config.showInternals or config.warnScopelessReads or (hooks and next(hooks) ~= nil) then
		local implementation = instrumented()
		implementation.configure(config)
		implementation.setHooks(hooks)
		install(implementation)
	else
		install(createConstructors(scheduler))
	end
end

if not setupTime then
	local implementation = instrumented()
	legacy = implementation
	install(implementation)
end

local function configure(options: Config)
	if options.showInternals ~= nil then
		config.showInternals = options.showInternals
	end
	if options.warnScopelessReads ~= nil then
		config.warnScopelessReads = options.warnScopelessReads
	end
	if options.report ~= nil then
		config.report = options.report
	end
	if not setupTime then
		(legacy :: typeof(instrumented())).configure(options)
	else
		selectImplementation()
	end
end

local function setHooks(value: Hooks?)
	hooks = if value then table.clone(value) else nil
	if not setupTime then
		(legacy :: typeof(instrumented())).setHooks(hooks)
	else
		selectImplementation()
	end
end

local function beginSetup()
	if not setupTime then
		setupTime = true
		scheduler = DefaultScheduler.capture()
		Signals.batch = scheduler.batch
		Signals.flush = scheduler.flush
		Signals.schedule = scheduler.schedule
	end
end

local function enableDebug(options: Config?)
	beginSetup()
	explicitDebug = true
	configure(options or { showInternals = true, warnScopelessReads = true })
end

local function disableDebug()
	beginSetup()
	explicitDebug = false
	hooks = nil
	configure({ showInternals = false, warnScopelessReads = false })
end

local function loadScheduler(value: Scheduler?)
	if value then
		assert(type(value.schedule) == "function", "Signals: scheduler.schedule must be a function")
		assert(type(value.flush) == "function", "Signals: scheduler.flush must be a function")
		assert(type(value.batch) == "function", "Signals: scheduler.batch must be a function")
	end
	setupTime = true
	scheduler = if value then table.clone(value) else DefaultScheduler.capture()
	selectImplementation()
	Signals.batch = scheduler.batch
	Signals.flush = scheduler.flush
	Signals.schedule = scheduler.schedule
end

local function getDebugState(getter: any): any
	return if debugStates then debugStates[getter] else nil
end

Signals.configure = configure
Signals.setHooks = setHooks
Signals.enableDebug = enableDebug
Signals.disableDebug = disableDebug
Signals.loadScheduler = loadScheduler
Signals.getDebugState = getDebugState
Signals.batch = scheduler.batch
Signals.flush = scheduler.flush
Signals.schedule = scheduler.schedule

return Signals
