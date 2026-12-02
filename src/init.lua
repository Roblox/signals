--!strict
local Signals = require(script.Signals)
local SignalsExperimental = require(script.SignalsExperimental)

export type getter<T> = Signals.getter<T>
export type setter<T> = Signals.setter<T>
export type update<T> = Signals.update<T>
export type equals<T> = Signals.equals<T>
export type dispose = Signals.dispose

export type scope = Signals.scope

export type SignalOptions = Signals.SignalOptions
export type EffectOptions = Signals.EffectOptions
export type Config = Signals.Config
export type Hooks = Signals.Hooks
export type Scheduler = Signals.Scheduler

local exports = Signals :: typeof(Signals) & { onDisposed: typeof(SignalsExperimental.onDisposed) }
exports.onDisposed = SignalsExperimental.onDisposed

return exports
