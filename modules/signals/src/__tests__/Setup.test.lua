local Packages = script:FindFirstAncestor("Signals").Parent
local Jest = require(Packages.Dev.JestGlobals)
local expect, it = Jest.expect, Jest.it
local Signals = require(script.Parent.Parent.Signals)

Jest.beforeEach(function()
	Signals.disableDebug()
	Signals.loadScheduler()
end)

Jest.afterEach(function()
	Signals.disableDebug()
	Signals.loadScheduler()
end)

it("selects constructors without rewriting existing sources or saved references", function()
	local savedPlain = Signals.createSignal
	local plain = savedPlain(0)
	Signals.enableDebug()
	local savedDebug = Signals.createSignal
	local debugged, set = savedDebug(0)
	Signals.disableDebug()
	local later = Signals.createSignal(0)
	local fromSaved = savedDebug(0)
	set(1)
	expect(savedPlain == savedDebug).toEqual(false)
	expect(Signals.getDebugState(plain)).toEqual(nil)
	expect(Signals.getDebugState(later)).toEqual(nil)
	expect(Signals.getDebugState(debugged).value).toEqual(1)
	expect(Signals.getDebugState(fromSaved) ~= nil).toEqual(true)
end)

it("copies hooks and keeps existing graphs on their selected instrumentation", function()
	local _, setBefore = Signals.createSignal(0)
	local calls = 0
	local hooks = {
		onSignalSet = function()
			calls += 1
		end,
	}
	Signals.setHooks(hooks)
	local _, setDuring = Signals.createSignal(0)
	hooks.onSignalSet = function()
		error("mutated hook")
	end
	Signals.setHooks(nil)
	local _, setAfter = Signals.createSignal(0)
	setBefore(1)
	setDuring(1)
	setAfter(1)
	expect(calls).toEqual(1)
end)

it("tracks scopeless reads across setup selections and releases depth after errors", function()
	local reports = 0
	Signals.enableDebug({ showInternals = false, warnScopelessReads = true })
	Signals.configure({
		report = function()
			reports += 1
		end,
	})
	local old = Signals.createSignal(1)
	Signals.setHooks({ onSignalSet = function() end })
	local computed = Signals.createComputed(function()
		return old()
	end)
	expect(computed(false)).toEqual(1)
	expect(reports).toEqual(1)
	local failing = Signals.createComputed(function(): number
		old()
		error("evaluation failed")
	end)
	local ok = pcall(function()
		failing(false)
	end)
	expect(ok).toEqual(false)
	expect(reports).toEqual(2)
	old()
	expect(reports).toEqual(2)
end)

it("keeps pending work on its original scheduler", function()
	local queue = {}
	local flush = function()
		while #queue > 0 do
			assert(table.remove(queue, 1))()
		end
	end
	Signals.loadScheduler({
		schedule = function(work)
			table.insert(queue, work)
		end,
		flush = flush,
		batch = function(work)
			work()
			flush()
		end,
	})
	local get, set = Signals.createSignal(0, nil, nil, { flushOnSet = false })
	local values = {}
	local stop = Signals.createEffect(function(scope)
		table.insert(values, get(scope))
	end)
	set(1)
	Signals.loadScheduler()
	Signals.flush()
	expect(values).toEqual({ 0 })
	flush()
	expect(values).toEqual({ 0, 1 })
	stop()
end)

it("does not reenter a disposed effect when cleanup writes its source", function()
	local get, set = Signals.createSignal(0)
	local runs, cleanups = 0, 0
	local stop = Signals.createEffect(function(scope)
		get(scope)
		runs += 1
		return function()
			cleanups += 1
			set(1)
		end
	end, nil, nil, { cleanup = true })
	stop()
	stop()
	expect(runs).toEqual(1)
	expect(cleanups).toEqual(1)
end)

it("supports dependencies crossing instrumented and plain graphs", function()
	local get, set = Signals.createSignal(1)
	Signals.enableDebug({ showInternals = true, warnScopelessReads = false })
	local derived = Signals.createComputed(function(scope)
		return get(scope) * 2
	end)
	Signals.disableDebug()
	local values = {}
	local stop = Signals.createEffect(function(scope)
		table.insert(values, derived(scope))
	end)
	set(2)
	expect(values).toEqual({ 2, 4 })
	stop()
end)
