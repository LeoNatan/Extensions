//
//  LNLiveActivities.swift
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

import Combine

// Wraps the AnyPublisher<[State], Error> that ActivityCenter.observeDescriptor(Content)States(matching:)
// returned (passed in at +1), so that it publishes no activities while isDisabled() returns true, and returns the
// wrapper at +1. The State types aren't in the SDK, so their type metadata is passed in and opened here.
@_cdecl("LNLiveActivitiesFilterDescriptorStates")
func LNLiveActivitiesFilterDescriptorStates(_ publisher: UnsafeMutableRawPointer, _ stateType: UnsafeRawPointer, _ isDisabled: @convention(c) () -> Bool) -> UnsafeMutableRawPointer
{
	// AnyPublisher is a frozen struct holding a single box reference.
	let box = Unmanaged<AnyObject>.fromOpaque(publisher).takeRetainedValue()

	func filter<State>(_: State.Type) -> AnyObject
	{
		let states = unsafeBitCast(box, to: AnyPublisher<[State], any Error>.self)
		let filtered = states.map { isDisabled() ? [] : $0 }.eraseToAnyPublisher()
		return unsafeBitCast(filtered, to: AnyObject.self)
	}

	let type = unsafeBitCast(stateType, to: Any.Type.self)
	return Unmanaged.passRetained(_openExistential(type, do: filter)).toOpaque()
}
