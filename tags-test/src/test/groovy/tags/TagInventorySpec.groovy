package tags

import spock.lang.Unroll

class TagInventorySpec extends TagsApiSpec {
	static String fixtureApi

	def setupSpec() {
		fixtureApi = requiredEnvironment('FIXTURE_API')
		waitForStatus("${fixtureApi}/tags.json", 200)
	}

	def 'category discovery includes empty categories and reset preserves them'() {
		when:
		def categories = http('GET', "${api}/tags/categories")
		def trailing = http('GET', "${api}/tags/categories/")
		assert create('course', 'Starter').statusCode() == 201
		assert http('DELETE', "${api}/tags").statusCode() == 204
		def afterReset = http('GET', "${api}/tags/categories")

		then:
		categories.statusCode() == 200
		categories.contentType().startsWith('application/json')
		categories.jsonPath().getList('') == [
			[id: 'cuisine', name: 'Küche', color: '#93c5fd'],
			[id: 'dietary-style', name: 'Ernährungsweise', color: '#86efac'],
			[id: 'course', name: 'Gang', color: '#d8b4fe'],
			[id: 'other', name: 'Sonstiges', color: '#9ca3af']
		]
		trailing.jsonPath().getList('') == categories.jsonPath().getList('')
		afterReset.jsonPath().getList('') == categories.jsonPath().getList('')
	}

	def 'inventory responses use the documented shape and category order'() {
		given:
		def fixtureResponse = http('GET', "${fixtureApi}/tags.json")
		assert fixtureResponse.statusCode() == 200
		assert fixtureResponse.contentType().startsWith('application/json')
		fixtureResponse.jsonPath().getList('tags').each { Map entry ->
			assert create(entry.category as String, entry.name as String).statusCode() == 201
		}

		when:
		def inventory = http('GET', "${api}/tags")
		def filtered = http('GET', "${api}/tags?category=dietary-style")
		def other = http('GET', "${api}/tags?category=other")
		def invalidFilter = http('GET', "${api}/tags?category=unknown")

		then:
		inventory.statusCode() == 200
		inventory.contentType().startsWith('application/json')
		inventory.jsonPath().getList('category') == [
			'cuisine',
			'dietary-style',
			'course',
			'other'
		]
		inventory.jsonPath().getList('id').every { it ==~ /^(cuisine|dietary-style|course|other)-[a-z0-9]+$/ }
		inventory.jsonPath().getList('name').containsAll([
			'Thai',
			'Gluten-free',
			'Crème brûlée'
		])
		filtered.statusCode() == 200
		filtered.jsonPath().getList('category').every { it == 'dietary-style' }
		other.statusCode() == 200
		other.jsonPath().getList('category') == ['other']
		other.jsonPath().getList('name') == ['General']
		invalidFilter.statusCode() == 422
		invalidFilter.contentType().startsWith('application/problem+json')
		invalidFilter.jsonPath().getString('code') == 'invalid-category'
		invalidFilter.jsonPath().getString('errors[0].queryParameter') == 'category'
		invalidFilter.jsonPath().get('field') == null
	}

	@Unroll
	def 'normalized duplicate #existing and #duplicate returns collision without changing spelling'() {
		given:
		assert create('dietary-style', existing).statusCode() == 201

		when:
		def rejected = create('dietary-style', duplicate)
		def stored = http('GET', "${api}/tags").jsonPath().getList('')

		then:
		rejected.statusCode() == 409
		rejected.contentType().startsWith('application/problem+json')
		rejected.jsonPath().getString('code') == 'tag-collision'
		rejected.jsonPath().getString('errors[0].pointer') == '/name'
		stored.size() == 1
		stored[0].name == existing
		stored[0].id == "dietary-style-${key}"
		stored[0].id.substring('dietary-style-'.length()) ==~ /^[a-z0-9]+$/

		where:
		existing       | duplicate      | key
		'Gluten-free'  | 'Gluten-free'  | 'glutenfree'
		'Gluten-free'  | 'gluten free'  | 'glutenfree'
		'Gluten_Free'  | 'glutenfree'   | 'glutenfree'
		'Straße'       | 'Strasse'      | 'strasse'
		'Crème brûlée' | 'Creme Brulee' | 'cremebrulee'
		'Café'         | 'Cafe\u0301'   | 'cafe'
	}

	def 'same identity key in different categories creates independent tags'() {
		when:
		def first = create('cuisine', 'Soup')
		def second = create('course', 'Soup')
		def third = create('other', 'Soup')

		then:
		first.statusCode() == 201
		second.statusCode() == 201
		first.jsonPath().getString('id') == 'cuisine-soup'
		second.jsonPath().getString('id') == 'course-soup'
		third.statusCode() == 201
		third.jsonPath().getString('id') == 'other-soup'
	}

	@Unroll
	def 'invalid display name #name is rejected without creating inventory'() {
		when:
		def response = create('course', name)

		then:
		response.statusCode() == 422
		response.contentType().startsWith('application/problem+json')
		response.jsonPath().getString('code') == 'invalid-tag-name'
		response.jsonPath().getString('errors[0].pointer') == '/name'
		http('GET', "${api}/tags").jsonPath().getList('').isEmpty()

		where:
		name << [
			'',
			' \u00a0 ',
			'a' * 101,
			'!!!',
			'\u0301',
			'ø',
			'漢',
			'漢字',
			'caféø',
			'a\nb'
		]
	}

	def 'display names normalize Unicode whitespace and NFC while inventory sorts by display'() {
		when:
		def normalized = create('course', '\u00a0Cafe\u0301\u00a0')
		def punctuated = create('course', 'A-y')
		def symbol = create('course', 'A!z')
		def cuisine = create('cuisine', 'Thai')

		then:
		normalized.statusCode() == 201
		normalized.jsonPath().getString('name') == 'Café'
		normalized.jsonPath().getString('id') == 'course-cafe'
		punctuated.statusCode() == 201
		symbol.statusCode() == 201
		cuisine.statusCode() == 201
		http('GET', "${api}/tags").jsonPath().getList('name') == ['Thai', 'A!z', 'A-y', 'Café']
	}

	def 'delete rejects assigned inventory tags and succeeds when unused'() {
		given:
		def tag = create('cuisine', 'Thai').jsonPath().getMap('')
		assert http('PUT', "${api}/tags/recipes/r/assignments/${tag.id}").statusCode() == 204

		when:
		def inUse = http('DELETE', "${api}/tags/${tag.id}")
		def missing = http('DELETE', "${api}/tags/missing")

		then:
		inUse.statusCode() == 409
		inUse.jsonPath().getString('code') == 'tag-in-use'
		inUse.jsonPath().get('errors') == null
		inUse.jsonPath().get('field') == null
		missing.statusCode() == 404
		missing.jsonPath().getString('code') == 'tag-not-found'
		http('DELETE', "${api}/tags/recipes/r/assignments/${tag.id}").statusCode() == 204
		http('DELETE', "${api}/tags/${tag.id}").statusCode() == 204
	}
}
