local Root = script:FindFirstAncestor("Signals")
local Packages = Root.Parent

local JestGlobals = require(Packages.Dev.JestGlobals)
local expect = JestGlobals.expect
local it = JestGlobals.it
local afterEach = JestGlobals.afterEach

local SignalsScheduler = require(Packages.SignalsScheduler)
local batch = SignalsScheduler.batch

local Signals = require(script.Parent.Parent.Signals)

afterEach(function()
	Signals.setHooks(nil)
end)

it("pairs profiling hooks on successful computed and effect runs", function()
	local events = {}
	Signals.setHooks({
		beginComputedEval = function()
			table.insert(events, "computed begin")
			return 1
		end,
		endComputedEval = function(startedAt)
			expect(startedAt).toEqual(1)
			table.insert(events, "computed end")
		end,
		beginEffectRun = function()
			table.insert(events, "effect begin")
			return 2
		end,
		endEffectRun = function(startedAt, name)
			expect(startedAt).toEqual(2)
			expect(name).toEqual("named effect")
			table.insert(events, "effect end")
		end,
	})

	local computed = Signals.createComputed(function(_scope)
		return "value"
	end)
	expect(computed(false)).toEqual("value")
	local dispose = Signals.createEffect(function(_scope) end, nil, "named effect")
	dispose()

	expect(events).toEqual({ "computed begin", "computed end", "effect begin", "effect end" })
end)

it("pairs profiling hooks when a computed or effect errors", function()
	local events = {}
	Signals.setHooks({
		beginComputedEval = function()
			table.insert(events, "computed begin")
			return 1
		end,
		endComputedEval = function(startedAt)
			expect(startedAt).toEqual(1)
			table.insert(events, "computed end")
		end,
		beginEffectRun = function()
			table.insert(events, "effect begin")
			return 2
		end,
		endEffectRun = function(startedAt, name)
			expect(startedAt).toEqual(2)
			expect(name).toEqual("failing effect")
			table.insert(events, "effect end")
		end,
	})
	local computed = Signals.createComputed(function(_scope)
		error("computed failed")
	end)
	expect(function()
		computed(false)
	end).toThrow("computed failed")
	expect(function()
		Signals.createEffect(function(_scope)
			error("effect failed")
		end, nil, "failing effect")
	end).toThrow("effect failed")
	expect(events).toEqual({ "computed begin", "computed end", "effect begin", "effect end" })
end)

it("reports signal sets and the number of notified observers", function()
	local setCount = 0
	local notified = {}
	Signals.setHooks({
		onSignalSet = function()
			setCount += 1
		end,
		onSignalNotify = function(count)
			table.insert(notified, count)
		end,
	})
	local get, set = Signals.createSignal(0)
	local disposeA = Signals.createEffect(function(scope)
		get(scope)
	end)
	local disposeB = Signals.createEffect(function(scope)
		get(scope)
	end)
	set(1)
	disposeA()
	disposeB()
	set(2)
	set(2)
	expect(setCount).toEqual(2)
	expect(notified).toEqual({ 2, 0 })
	Signals.setHooks(nil)
	set(3)
	if require(Packages.SignalsFlags).SignalsSetupTimeConfiguration then
		expect(setCount).toEqual(3)
		expect(notified).toEqual({ 2, 0, 0 })
	else
		expect(setCount).toEqual(2)
		expect(notified).toEqual({ 2, 0 })
	end
end)
local SignalsEffectCleanup = require(Packages.SignalsFlags).SignalsEffectCleanup

it("identifies functions and callable tables", function()
	local callable = setmetatable({}, {
		__call = function() end,
	})
	expect(Signals.isCallable(function() end)).toEqual(true)
	expect(Signals.isCallable(callable)).toEqual(true)
	expect(Signals.isCallable({})).toEqual(false)
	expect(Signals.isCallable(1)).toEqual(false)
end)

it("does not mistake a protected metatable for a callable table", function()
	local protected = setmetatable({}, {
		__metatable = "locked",
	})
	expect(Signals.isCallable(protected)).toEqual(false)
end)

local RUNS = 10

it("notifies without flushing inside an enclosing batch", function()
	local get, set = Signals.createSignal(0, nil, nil, { flushOnSet = false })
	local observed = {}
	local dispose = Signals.createEffect(function(scope)
		table.insert(observed, get(scope))
	end)

	batch(function()
		set(1)
		set(function(previous)
			return previous + 1
		end)
		expect(observed).toEqual({ 0 })
	end)
	expect(observed).toEqual({ 0, 2 })
	dispose()
end)

it("leaves work pending when a no-flush signal is set outside a batch", function()
	local get, set = Signals.createSignal(0, nil, nil, { flushOnSet = false })
	local observed = {}
	local dispose = Signals.createEffect(function(scope)
		table.insert(observed, get(scope))
	end)
	set(1)
	expect(get(false)).toEqual(1)
	expect(observed).toEqual({ 0 })
	SignalsScheduler.flush()
	expect(observed).toEqual({ 0, 1 })
	dispose()
end)
it("allows a scope to decline observing a signal", function()
	local get, set = Signals.createSignal(1)
	local observations = 0
	local scope = function(_source)
		observations += 1
		return nil
	end

	expect(get(scope)).toEqual(1)
	expect(observations).toEqual(1)
	set(2)
	expect(get(scope)).toEqual(2)
	expect(observations).toEqual(2)
end)

it("allows a scope to decline observing a computed", function()
	local get, set = Signals.createSignal(1)
	local computed = Signals.createComputed(function(scope)
		return get(scope) * 2
	end)
	local observations = 0
	local scope = function(_source)
		observations += 1
		return nil
	end

	expect(computed(scope)).toEqual(2)
	expect(observations).toEqual(1)
	set(2)
	expect(computed(scope)).toEqual(4)
	expect(observations).toEqual(2)
end)

it("should execute an effect only once with no dependencies", function()
	local count = 0

	local dispose = Signals.createEffect(function(_scope)
		count += 1
	end)

	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)

	dispose()

	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
end)

it("should be fine to call dispose multiple times", function()
	local count = 0

	local dispose = Signals.createEffect(function(_scope)
		count += 1
	end)

	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)

	dispose()

	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)

	dispose()

	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
end)

it("should execute an effect when a dependency changes", function()
	local count = 0
	local get, set = Signals.createSignal(0)

	local dispose = Signals.createEffect(function(scope)
		get(scope)
		count += 1
	end) -- effect should fire once

	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)
	task.wait()
	expect(count).toEqual(1)

	set(1) -- effect should fire again

	task.wait()
	expect(count).toEqual(2)
	task.wait()
	expect(count).toEqual(2)
	task.wait()
	expect(count).toEqual(2)

	set(2) -- effect should fire once more

	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)

	set(2) -- effect should not fire if source did not change

	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)

	dispose() -- dispose should not change value

	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)

	set(3) -- should be a no-op after being disposed

	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)
	task.wait()
	expect(count).toEqual(3)
end)

it("should support dynamic/changing dependencies", function()
	local countA, countB = 0, 0
	local getToggle, setToggle = Signals.createSignal(true)
	local getA, setA = Signals.createSignal(0)
	local getB, setB = Signals.createSignal(0)

	local dispose = Signals.createEffect(function(scope)
		if getToggle(scope) then
			countA += 1
			getA(scope)
		else
			countB += 1
			getB(scope)
		end
	end) -- effect should fire once

	task.wait()
	expect(countA).toEqual(1)
	expect(countB).toEqual(0)
	task.wait()
	expect(countA).toEqual(1)
	expect(countB).toEqual(0)
	task.wait()
	expect(countA).toEqual(1)
	expect(countB).toEqual(0)

	setA(1) -- should re-run effect

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(0)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(0)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(0)

	setB(1) -- should not re-run effect

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(0)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(0)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(0)

	setToggle(false) -- should re-run effect

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(1)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(1)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(1)

	setA(2) -- should not re-run effect

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(1)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(1)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(1)

	setB(2) -- should re-run effect

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)

	dispose() -- should not re-run effect

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)

	setA(3) -- should not re-run effect after being disposed

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)

	setB(3) -- should not re-run effect after being disposed

	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
	task.wait()
	expect(countA).toEqual(2)
	expect(countB).toEqual(2)
end)

it("should execute effects once per state update for simple graphs", function()
	local sum = 0

	local getA, setA = Signals.createSignal(1)
	local getB, setB = Signals.createSignal(2)
	local getC, setC = Signals.createSignal(3)

	for i = 1, RUNS do
		local function getPadding()
			return 39 * (i - 1)
		end

		task.wait()
		expect(sum).toEqual(0 + getPadding())

		local dispose1 = Signals.createEffect(function(scope)
			sum = sum + getA(scope)
		end)
		local dispose2 = Signals.createEffect(function(scope)
			sum = sum + getA(scope)
		end)
		local dispose3 = Signals.createEffect(function(scope)
			sum = sum + getA(scope)
		end)

		task.wait()
		expect(sum).toEqual(3 + getPadding())

		local dispose4 = Signals.createEffect(function(scope)
			sum = sum + getB(scope)
		end)
		local dispose5 = Signals.createEffect(function(scope)
			sum = sum + getB(scope)
		end)
		local dispose6 = Signals.createEffect(function(scope)
			sum = sum + getB(scope)
		end)

		task.wait()
		expect(sum).toEqual(9 + getPadding())

		local dispose7 = Signals.createEffect(function(scope)
			sum = sum + getC(scope)
		end)
		local dispose8 = Signals.createEffect(function(scope)
			sum = sum + getC(scope)
		end)
		local dispose9 = Signals.createEffect(function(scope)
			sum = sum + getC(scope)
		end)

		task.wait()
		expect(sum).toEqual(18 + getPadding())

		setA(getB(false))
		task.wait()
		expect(sum).toEqual(24 + getPadding())

		setB(getC(false))
		task.wait()
		expect(sum).toEqual(33 + getPadding())

		setC(getA(false))
		task.wait()
		expect(sum).toEqual(39 + getPadding())

		dispose1()
		dispose2()
		dispose3()
		dispose4()
		dispose5()
		dispose6()
		dispose7()
		dispose8()
		dispose9()

		task.wait()
		expect(sum).toEqual(39 + getPadding())

		setA(1)
		setB(2)
		setC(3)

		task.wait()
		expect(sum).toEqual(39 + getPadding())
	end

	task.wait()
	expect(sum).toBe(39 * RUNS)
end)

it("should execute effects once per state update for complex graphs (with effect batching enabled)", function()
	local sum = 0

	local getA, setA = Signals.createSignal(1)
	local getB, setB = Signals.createSignal(2)
	local getC, setC = Signals.createSignal(3)

	local getD = Signals.createComputed(function(scope)
		return getA(scope) + getB(scope) + getC(scope)
	end)
	local getE = Signals.createComputed(function(scope)
		return getA(scope) + getB(scope) + getC(scope) + getD(scope)
	end)
	local getF = Signals.createComputed(function(scope)
		return getA(scope) + getB(scope) + getC(scope) + getD(scope) + getE(scope)
	end)
	local getG = Signals.createComputed(function(scope)
		return getE(scope) + getF(scope)
	end)
	local getH = Signals.createComputed(function(scope)
		return getF(scope) + getG(scope)
	end)
	local getI = Signals.createComputed(function(scope)
		return getF(scope) + getG(scope) + getA(scope)
	end)
	local getJ = Signals.createComputed(function(scope)
		return getF(scope) + getH(scope) + getD(scope) + getI(scope)
	end) -- J = 151

	for i = 1, RUNS do
		local function getPadding()
			return ((3 * 151) + (3 * 177)) * (i - 1)
		end

		local dispose1 = Signals.createEffect(function(scope)
			sum = sum + getJ(scope)
		end)
		local dispose2 = Signals.createEffect(function(scope)
			sum = sum + getJ(scope)
		end)
		local dispose3 = Signals.createEffect(function(scope)
			sum = sum + getJ(scope)
		end)

		task.wait()
		expect(sum).toEqual((3 * 151) + getPadding())

		batch(function()
			setA(getB(false)) -- J = 177
			setB(getC(false)) -- J = 202
			setC(getA(false)) -- J = 177
		end)

		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + getPadding())

		dispose1()
		dispose2()
		dispose3()

		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + getPadding())

		batch(function()
			setA(1)
			setB(2)
			setC(3)
		end)

		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + getPadding())
	end

	task.wait()
	expect(sum).toEqual(((3 * 151) + (3 * 177)) * RUNS)
end)

it("should execute effects once per state update for complex graphs", function()
	local sum = 0

	local getA, setA = Signals.createSignal(1)
	local getB, setB = Signals.createSignal(2)
	local getC, setC = Signals.createSignal(3)

	local getD = Signals.createComputed(function(scope)
		return getA(scope) + getB(scope) + getC(scope)
	end)
	local getE = Signals.createComputed(function(scope)
		return getA(scope) + getB(scope) + getC(scope) + getD(scope)
	end)
	local getF = Signals.createComputed(function(scope)
		return getA(scope) + getB(scope) + getC(scope) + getD(scope) + getE(scope)
	end)
	local getG = Signals.createComputed(function(scope)
		return getE(scope) + getF(scope)
	end)
	local getH = Signals.createComputed(function(scope)
		return getF(scope) + getG(scope)
	end)
	local getI = Signals.createComputed(function(scope)
		return getF(scope) + getG(scope) + getA(scope)
	end)
	local getJ = Signals.createComputed(function(scope)
		return getF(scope) + getH(scope) + getD(scope) + getI(scope)
	end) -- J = 151

	for i = 1, RUNS do
		local function getPadding()
			return ((3 * 151) + (3 * 177) + (3 * 202) + (3 * 177)) * (i - 1)
		end

		local dispose1 = Signals.createEffect(function(scope)
			sum = sum + getJ(scope)
		end)
		local dispose2 = Signals.createEffect(function(scope)
			sum = sum + getJ(scope)
		end)
		local dispose3 = Signals.createEffect(function(scope)
			sum = sum + getJ(scope)
		end)

		task.wait()
		expect(sum).toEqual((3 * 151) + getPadding())

		setA(getB(false)) -- J = 177
		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + getPadding())

		setB(getC(false)) -- J = 202
		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + (3 * 202) + getPadding())

		setC(getA(false)) -- J = 177
		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + (3 * 202) + (3 * 177) + getPadding())

		dispose1()
		dispose2()
		dispose3()

		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + (3 * 202) + (3 * 177) + getPadding())

		setA(1)
		setB(2)
		setC(3)

		task.wait()
		expect(sum).toEqual((3 * 151) + (3 * 177) + (3 * 202) + (3 * 177) + getPadding())
	end

	task.wait()
	expect(sum).toEqual(((3 * 151) + (3 * 177) + (3 * 202) + (3 * 177)) * RUNS)
end)

-- From: https://fluff.blog/2024/07/14/glitches-in-dynamic-reactive-graphs.html
it("should correctly handle processing updates for dynamic graphs", function()
	local getHasSubGraph, setHasSubGraph = Signals.createSignal(true)

	local getOuter = Signals.createComputed(function(scope): Signals.getter<boolean>?
		if getHasSubGraph(scope) then
			return Signals.createComputed(function(innerScope)
				return getHasSubGraph(innerScope)
			end)
		else
			return nil
		end
	end)

	local outerIsNil = 0
	local innerIsTrue = 0
	local innerIsFalse = 0

	local dispose = Signals.createEffect(function(scope)
		local getInner = getOuter(scope)
		if getInner == nil then
			outerIsNil += 1
		else
			if getInner(false) then
				innerIsTrue += 1
			else
				innerIsFalse += 1
			end
		end
	end)

	task.wait()
	expect(outerIsNil).toEqual(0)
	expect(innerIsTrue).toEqual(1)
	expect(innerIsFalse).toEqual(0)

	setHasSubGraph(false)

	task.wait()
	expect(outerIsNil).toEqual(1)
	expect(innerIsTrue).toEqual(1)
	expect(innerIsFalse).toEqual(0)

	dispose()

	task.wait()
	expect(outerIsNil).toEqual(1)
	expect(innerIsTrue).toEqual(1)
	expect(innerIsFalse).toEqual(0)
end)

it("should support nested ephemeral signals", function()
	local getOuterEnabled, setOuterEnabled = Signals.createSignal(false)

	local getEnabled = Signals.createComputed(function(scope)
		local getInnerEnabled = Signals.createComputed(function(innerScope)
			return getOuterEnabled(innerScope)
		end)
		return getInnerEnabled(scope)
	end)

	expect(getEnabled(false)).toEqual(false)

	task.wait()
	task.wait()
	task.wait()

	setOuterEnabled(true)
	task.wait()

	expect(getEnabled(false)).toEqual(true)
end)

it("should not compute until first read", function()
	local getSignal, setSignal = Signals.createSignal(1)
	local computeCount = 0

	local getComputed = Signals.createComputed(function(scope)
		computeCount += 1
		return getSignal(scope) * 2
	end)

	expect(computeCount).toEqual(0) -- not computed until it is read

	setSignal(2)
	task.wait()
	expect(computeCount).toEqual(0) -- still not read

	local value = getComputed(false) -- now it computes as the getter reads it
	expect(computeCount).toEqual(1)
	expect(value).toEqual(4)
end)

it("should handle setting signals inside effects", function()
	local getSignalA, setSignalA = Signals.createSignal(0)
	local getSignalB, setSignalB = Signals.createSignal(0)
	local effectACount = 0
	local effectBCount = 0

	local dispose2 = Signals.createEffect(function(scope)
		getSignalB(scope)
		effectBCount += 1
	end)

	local dispose1 = Signals.createEffect(function(scope)
		local val = getSignalA(scope)
		effectACount += 1
		if val > 0 then
			setSignalB(val * 2)
		end
	end)

	task.wait()
	expect(effectACount).toEqual(1)
	expect(effectBCount).toEqual(1)

	setSignalA(5)
	task.wait()
	expect(getSignalB(false)).toEqual(10)
	expect(effectACount).toEqual(2)
	expect(effectBCount).toEqual(2)

	dispose1()
	dispose2()
end)

it("should support chained signal updates across effects", function()
	local getA, setA = Signals.createSignal(0)
	local getB, setB = Signals.createSignal(0)
	local getC, setC = Signals.createSignal(0)

	local dispose1 = Signals.createEffect(function(scope)
		local val = getA(scope)
		if val > 0 then
			setB(val + 1)
		end
	end)

	local dispose2 = Signals.createEffect(function(scope)
		local val = getB(scope)
		if val > 0 then
			setC(val + 1)
		end
	end)

	task.wait()
	expect(getA(false)).toEqual(0)
	expect(getB(false)).toEqual(0)
	expect(getC(false)).toEqual(0)

	setA(1)
	task.wait()
	expect(getA(false)).toEqual(1)
	expect(getB(false)).toEqual(2)
	expect(getC(false)).toEqual(3)

	dispose1()
	dispose2()
end)

it("should handle reading same signal multiple times in one scope", function()
	local getSignal, setSignal = Signals.createSignal(1)
	local count = 0

	local dispose = Signals.createEffect(function(scope)
		local _a = getSignal(scope)
		local _b = getSignal(scope)
		local _c = getSignal(scope)
		count += 1
	end)

	task.wait()
	expect(count).toEqual(1)

	setSignal(2)
	task.wait()
	expect(count).toEqual(2) -- should only run once, not three times

	dispose()
end)

it("should handle multiple effects depending on same computed", function()
	local get, set = Signals.createSignal(1)
	local getComputed = Signals.createComputed(function(scope)
		return get(scope) * 2
	end)

	local count1, count2, count3 = 0, 0, 0

	local dispose1 = Signals.createEffect(function(scope)
		getComputed(scope)
		count1 += 1
	end)

	local dispose2 = Signals.createEffect(function(scope)
		getComputed(scope)
		count2 += 1
	end)

	local dispose3 = Signals.createEffect(function(scope)
		getComputed(scope)
		count3 += 1
	end)

	task.wait()
	expect(count1).toEqual(1)
	expect(count2).toEqual(1)
	expect(count3).toEqual(1)

	set(5)
	task.wait()
	expect(count1).toEqual(2)
	expect(count2).toEqual(2)
	expect(count3).toEqual(2)

	dispose1()
	dispose2()
	dispose3()
end)

it("should lazily initialize signals with function values", function()
	local initCount = 0
	local argumentCount = -1

	local get, set = Signals.createSignal(function(...)
		initCount += 1
		argumentCount = select("#", ...)
		return 100
	end)

	expect(initCount).toEqual(0) -- not yet initialized

	local value = get(false)
	expect(value).toEqual(100)
	expect(initCount).toEqual(1) -- initialized
	expect(argumentCount).toEqual(0) -- an initializer is not an update

	get(false)
	expect(initCount).toEqual(1) -- should only init once

	set(200)
	expect(get(false)).toEqual(200)
	expect(initCount).toEqual(1)
end)

it("should pass the stored value to a functional update", function()
	local get, set = Signals.createSignal(41)
	local received: number? = nil

	set(function(previous)
		received = previous
		return previous + 1
	end)

	expect(received).toEqual(41)
	expect(get(false)).toEqual(42)
end)

it("should handle table values with reference equality", function()
	local table1 = { value = 1 }
	local getSignal, setSignal = Signals.createSignal(table1)
	local count = 0

	local dispose = Signals.createEffect(function(scope)
		getSignal(scope)
		count += 1
	end)

	task.wait()
	expect(count).toEqual(1)

	setSignal(table1) -- same reference, should not trigger
	task.wait()
	expect(count).toEqual(1)

	local table2 = { value = 1 } -- different table reference, same contents, should trigger
	setSignal(table2)
	task.wait()
	expect(count).toEqual(2)

	setSignal(table2) -- same reference again, should not trigger
	task.wait()
	expect(count).toEqual(2)

	dispose()
end)

it("should recompute only when dependencies actually change", function()
	local getSignalA, setSignalA = Signals.createSignal(1)
	local getSignalB, setSignalB = Signals.createSignal(2)
	local computeCount = 0

	local getComputed = Signals.createComputed(function(scope)
		computeCount += 1
		return getSignalA(scope) + getSignalB(scope)
	end)

	expect(getComputed(false)).toEqual(3)
	expect(computeCount).toEqual(1)

	setSignalA(1) -- same value, should not recompute
	task.wait()
	expect(computeCount).toEqual(1)

	setSignalB(2) -- same value, should not recompute
	task.wait()
	expect(computeCount).toEqual(1)

	setSignalA(5) -- different value, should recompute
	expect(getComputed(false)).toEqual(7)
	expect(computeCount).toEqual(2)
end)

it("should handle reading signals after all effects are disposed", function()
	local getSignalA, setSignalA = Signals.createSignal(1)
	local getSignalB, setSignalB = Signals.createSignal(2)
	local count = 0

	local dispose1 = Signals.createEffect(function(scope)
		getSignalA(scope)
		count += 1
	end)

	local dispose2 = Signals.createEffect(function(scope)
		getSignalB(scope)
		count += 1
	end)

	task.wait()
	expect(count).toEqual(2)

	dispose1()
	dispose2()

	task.wait()
	expect(count).toEqual(2)

	-- signals should still be readable and settable
	expect(getSignalA(false)).toEqual(1)
	expect(getSignalB(false)).toEqual(2)

	setSignalA(10)
	setSignalB(20)

	expect(getSignalA(false)).toEqual(10)
	expect(getSignalB(false)).toEqual(20)

	task.wait()
	expect(count).toEqual(2) -- no phantom effects
end)

it("should handle nested batch calls", function()
	local getA, setA = Signals.createSignal(1)
	local getB, setB = Signals.createSignal(2)
	local getC, setC = Signals.createSignal(3)
	local count = 0

	local dispose = Signals.createEffect(function(scope)
		getA(scope)
		getB(scope)
		getC(scope)
		count += 1
	end)

	task.wait()
	expect(count).toEqual(1)

	batch(function()
		setA(10)
		batch(function()
			setB(20)
			setC(30)
		end)
	end)

	task.wait()
	expect(count).toEqual(2) -- should only run once for all updates
	expect(getA(false)).toEqual(10)
	expect(getB(false)).toEqual(20)
	expect(getC(false)).toEqual(30)

	dispose()
end)

it("reports a scopeless read in an effect once per call site", function()
	local reported = {}

	Signals.configure({
		warnScopelessReads = true,
		report = function(message)
			table.insert(reported, message)
		end,
	})

	local get = Signals.createSignal(1)
	local getTick, setTick = Signals.createSignal(0)

	get(false) -- deliberate, so nothing is reported
	expect(#reported).toEqual(0)

	get(nil) -- outside a reactive body, so no report
	expect(#reported).toEqual(0)

	local dispose = Signals.createEffect(function(scope)
		getTick(scope)
		get(nil)
	end)
	expect(#reported).toEqual(1)
	expect(string.find(reported[1], "without naming a scope", 1, true) ~= nil).toEqual(true)
	setTick(1)
	task.wait()
	expect(#reported).toEqual(1)
	dispose()

	Signals.configure({ warnScopelessReads = false, report = warn })
end)

it("exposes requested signal and computed debug state", function()
	Signals.configure({ showInternals = true })
	local get, set = Signals.createSignal(1, nil, "source")
	local computed = Signals.createComputed(function(scope)
		return get(scope) * 2
	end, nil, "derived")
	expect(Signals.getDebugState(get).name).toEqual("source")
	expect(Signals.getDebugState(computed).name).toEqual("derived")
	expect(get(false)).toEqual(1)
	expect(computed(false)).toEqual(2)
	set(2)
	expect(computed(false)).toEqual(4)
	expect(Signals.getDebugState(get).value).toEqual(2)
	expect(Signals.getDebugState(computed).value).toEqual(4)
	Signals.configure({ showInternals = false })
	local plain = Signals.createSignal(0)
	expect(Signals.getDebugState(plain)).toEqual(nil)
end)

it("runs returned cleanup when explicitly enabled", function()
	local get, set = Signals.createSignal(0)
	local order = {}
	local dispose = Signals.createEffect(function(scope)
		local value = get(scope)
		table.insert(order, `run {value}`)
		return function()
			table.insert(order, `cleanup {value}`)
		end
	end, nil, nil, { cleanup = true })

	set(1)
	task.wait()
	dispose()
	expect(order).toEqual({ "run 0", "cleanup 0", "run 1", "cleanup 1" })
end)

it("ignores returned cleanup when explicitly disabled", function()
	local get, set = Signals.createSignal(0)
	local cleanupCount = 0
	local dispose = Signals.createEffect(function(scope)
		get(scope)
		return function()
			cleanupCount += 1
		end
	end, nil, nil, { cleanup = false })

	set(1)
	task.wait()
	dispose()
	expect(cleanupCount).toEqual(0)
end)

if SignalsEffectCleanup then
	it("should run a returned cleanup before the next run of the effect", function()
		local get, set = Signals.createSignal(0)
		local order = {}

		local dispose = Signals.createEffect(function(scope)
			local value = get(scope)
			table.insert(order, `run {value}`)
			return function()
				table.insert(order, `cleanup {value}`)
			end
		end)

		task.wait()
		expect(order).toEqual({ "run 0" }) -- nothing to clean up yet

		set(1)

		task.wait()
		expect(order).toEqual({ "run 0", "cleanup 0", "run 1" })

		dispose()
	end)

	it("should run the last cleanup on dispose", function()
		local cleanupCount = 0

		local dispose = Signals.createEffect(function(_scope)
			return function()
				cleanupCount += 1
			end
		end)

		task.wait()
		expect(cleanupCount).toEqual(0)

		dispose()
		expect(cleanupCount).toEqual(1)

		dispose()
		expect(cleanupCount).toEqual(1) -- already cleaned up
	end)

	it("should keep running after a cleanup errors", function()
		local get, set = Signals.createSignal(0)
		local runCount = 0

		local dispose = Signals.createEffect(function(scope)
			get(scope)
			runCount += 1
			return function()
				error("cleanup blew up")
			end
		end)

		task.wait()
		expect(runCount).toEqual(1)

		set(1)

		task.wait()
		expect(runCount).toEqual(2)

		dispose()
	end)

	it("runs a returned cleanup when an effect disposes itself", function()
		local get, set = Signals.createSignal(0)
		local cleanupCount = 0
		local dispose: () -> ()
		dispose = Signals.createEffect(function(scope)
			if get(scope) == 1 then
				dispose()
			end
			return function()
				cleanupCount += 1
			end
		end)
		set(1)
		expect(cleanupCount).toEqual(2)
	end)
else
	it("ignores returned cleanup functions while the rollout flag is off", function()
		local called = false
		local dispose = Signals.createEffect(function(_scope)
			return function()
				called = true
			end
		end)
		dispose()
		expect(called).toEqual(false)
	end)
end

it("requires an external scheduler to defer effect work", function()
	expect(function()
		Signals.createEffect(function(_scope) end, function(work)
			work()
		end)
	end).toThrow("scheduleWork must defer")
end)

it("should defer every run, including the first, to an external scheduler", function()
	local get, set = Signals.createSignal(0)
	local queued = {}
	local runCount = 0

	local function scheduleWork(work: () -> ())
		table.insert(queued, work)
	end

	local function drain()
		local pending = queued
		queued = {}
		for _, work in pending do
			work()
		end
	end

	local dispose = Signals.createEffect(function(scope)
		get(scope)
		runCount += 1
	end, scheduleWork)

	task.wait()
	expect(runCount).toEqual(0) -- the first run waits for the host too
	expect(#queued).toEqual(1)

	drain()
	expect(runCount).toEqual(1)

	set(1)
	task.wait()
	expect(runCount).toEqual(1) -- still nothing until the host drains

	drain()
	expect(runCount).toEqual(2)

	dispose()
end)
