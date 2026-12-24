//
//  OSMMapDataTestCase.swift
//  GoMapTests
//
//  Created by Wolfgang Timme on 4/15/19.
//  Copyright © 2019 Bryce Cogswell. All rights reserved.
//

@testable import Go_Map__
import XCTest

class OSMMapDataTestCase: XCTestCase {
	var mapData: OsmMapData!
	var userDefaults: UserDefaults!

	override func setUp() {
		userDefaults = createDedicatedUserDefaults()
		mapData = OsmMapData()
	}

	override func tearDown() {
		mapData = nil
		userDefaults = nil
	}

	func testSetServerShouldAddThePathSeparatorSuffixIfItDoesNotExist() {
		let hostname = "https://example.com"
		let hostnameWithPathSeparatorSuffix = "\(hostname)/"
		XCTAssertEqual(OsmServer.serverForUrl(string: hostname)?.serverURL.absoluteString,
		               hostnameWithPathSeparatorSuffix)
	}

	func testSetServerShouldNotAddThePathSeparatorSuffixIfItAlreadyExists() {
		let hostname = "https://example.com/"
		XCTAssertEqual(OsmServer.serverForUrl(string: hostname)?.serverURL.absoluteString,
		               hostname)
	}

	private func makeClosedWay(_ coords: [(Double, Double)]) -> OsmWay {
		let way = mapData.createWay()
		var created: [OsmNode] = []
		for (lat, lon) in coords {
			let node = mapData.createNode(atLocation: LatLon(latitude: lat, longitude: lon))
			created.append(node)
			mapData.addNodeUnsafe(node, to: way, at: way.nodes.count)
		}
		if let first = created.first {
			mapData.addNodeUnsafe(first, to: way, at: way.nodes.count)
		}
		return way
	}

	private func assertEvenlySpacedCircle(_ way: OsmWay, file: StaticString = #filePath, line: UInt = #line) {
		XCTAssertTrue(way.isClosed(), file: file, line: line)
		let uniqueNodes = Array(way.nodes.dropLast())
		XCTAssertGreaterThanOrEqual(uniqueNodes.count, 6, file: file, line: line)
		XCTAssertEqual(Set(uniqueNodes.map(\.ident)).count, uniqueNodes.count, file: file, line: line)

		var center = way.centerPoint()
		center.lat = lat2latp(center.lat)
		let radii = uniqueNodes.map { hypot($0.latLon.lon - center.lon, lat2latp($0.latLon.lat) - center.lat) }
		let avgRadius = radii.reduce(0, +) / Double(radii.count)
		for r in radii {
			XCTAssertEqual(r, avgRadius, accuracy: avgRadius * 1e-6, file: file, line: line)
		}

		let chords = uniqueNodes.indices.map { i -> Double in
			let a = uniqueNodes[i]
			let b = uniqueNodes[(i + 1) % uniqueNodes.count]
			return hypot(b.latLon.lon - a.latLon.lon, lat2latp(b.latLon.lat) - lat2latp(a.latLon.lat))
		}
		let expectedChord = 2 * avgRadius * sin(.pi / Double(uniqueNodes.count))
		for chord in chords {
			XCTAssertEqual(chord, expectedChord, accuracy: avgRadius * 1e-6, file: file, line: line)
		}
	}

	func testCircularizeEnforcesMinimumSixNodesForTinyCircle() throws {
		// ~0.5m radius near equator: 6 * sqrt(0.5) ≈ 4.24 -> clamped to minimum 6 nodes
		let d = 0.0000045
		let way = makeClosedWay([
			(0, d),
			(d, 0),
			(0, -d),
			(-d, 0)
		])
		let action = try mapData.canCircularizeWay(way, nodeCount: 3)
		action()
		XCTAssertEqual(way.nodes.count - 1, 6)
		assertEvenlySpacedCircle(way)
	}

	func testCircularizeIncreasesNodeCountToSixTimesSqrtRadius() throws {
		// ~100m radius at 45° latitude: 6 * sqrt(100) = 60 nodes
		let lat0 = 45.0
		let dLat = 100.0 / 111_320.0
		let dLon = dLat / cos(lat0 * .pi / 180)
		let way = makeClosedWay([
			(lat0 + dLat, 0),
			(lat0, dLon),
			(lat0 - dLat, 0),
			(lat0, -dLon)
		])
		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()
		let count = way.nodes.count - 1
		XCTAssertGreaterThanOrEqual(count, 60)
		assertEvenlySpacedCircle(way)
	}

	func testCircularizeEvenlySpacesWayWithDuplicateNodeReference() throws {
		let d = 0.0001
		let n0 = mapData.createNode(atLocation: LatLon(latitude: d, longitude: 0))
		let n1 = mapData.createNode(atLocation: LatLon(latitude: 0, longitude: d))
		let n2 = mapData.createNode(atLocation: LatLon(latitude: -d, longitude: 0))
		let n3 = mapData.createNode(atLocation: LatLon(latitude: 0, longitude: -d))
		let way = mapData.createWay()
		for node in [n0, n1, n2, n1, n3, n0] {
			mapData.addNodeUnsafe(node, to: way, at: way.nodes.count)
		}
		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()
		assertEvenlySpacedCircle(way)
	}
}
