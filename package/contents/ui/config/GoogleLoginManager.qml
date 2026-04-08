import QtQuick 2.0

import "../lib"
import "../lib/Requests.js" as Requests

Item {
	id: session
	property string oauthScope: 'https://www.googleapis.com/auth/calendar https://www.googleapis.com/auth/tasks'
	property string deviceVerificationUrl: ''
	property string deviceUserCode: ''
	property string deviceCode: ''
	property int devicePollIntervalMs: 5000
	property double deviceCodeExpiresAt: 0
	property bool useManualCodeFlow: true
	readonly property bool isDeviceAuthPending: !!deviceCode
	readonly property string manualAuthorizationUrl: {
		var url = 'https://accounts.google.com/o/oauth2/v2/auth'
		url += '?client_id=' + encodeURIComponent(plasmoid.configuration.latestClientId)
		url += '&redirect_uri=' + encodeURIComponent('http://localhost')
		url += '&response_type=code'
		url += '&scope=' + encodeURIComponent(session.oauthScope)
		url += '&access_type=offline'
		url += '&prompt=consent'
		return url
	}

	Logger {
		id: logger
		showDebug: plasmoid.configuration.debugging
	}

	// Active Session
	readonly property bool isLoggedIn: !!plasmoid.configuration.accessToken
	readonly property bool needsRelog: {
		if (plasmoid.configuration.accessToken && plasmoid.configuration.latestClientId != plasmoid.configuration.sessionClientId) {
			return true
		} else if (!plasmoid.configuration.accessToken && plasmoid.configuration.access_token) {
			return true
		} else {
			return false
		}
	}

	// Data
	property var m_calendarList: ConfigSerializedString {
		id: m_calendarList
		configKey: 'calendarList'
		defaultValue: []
	}
	property alias calendarList: m_calendarList.value

	property var m_calendarIdList: ConfigSerializedString {
		id: m_calendarIdList
		configKey: 'calendarIdList'
		defaultValue: []

		function serialize() {
			plasmoid.configuration[configKey] = value.join(',')
		}
		function deserialize() {
			value = configValue.split(',')
		}
	}
	property alias calendarIdList: m_calendarIdList.value

	property var m_tasklistList: ConfigSerializedString {
		id: m_tasklistList
		configKey: 'tasklistList'
		defaultValue: []
	}
	property alias tasklistList: m_tasklistList.value

	property var m_tasklistIdList: ConfigSerializedString {
		id: m_tasklistIdList
		configKey: 'tasklistIdList'
		defaultValue: []

		function serialize() {
			plasmoid.configuration[configKey] = value.join(',')
		}
		function deserialize() {
			value = configValue.split(',')
		}
	}
	property alias tasklistIdList: m_tasklistIdList.value


	//--- Signals
	signal newAccessToken()
	signal sessionReset()
	signal error(string err)


	//---
	readonly property string authorizationCodeUrl: deviceVerificationUrl

	Timer {
		id: deviceAuthPollTimer
		interval: session.devicePollIntervalMs
		repeat: false
		onTriggered: session.pollDeviceAccessToken()
	}

	function beginLogin() {
		useManualCodeFlow = false
		resetDeviceAuthState()
		fetchDeviceCode()
	}

	function beginManualLogin() {
		resetDeviceAuthState()
		useManualCodeFlow = true
	}

	function fetchDeviceCode() {
		var url = 'https://oauth2.googleapis.com/device/code'
		var requestData = {
			client_id: plasmoid.configuration.latestClientId,
			scope: session.oauthScope,
		}
		if (plasmoid.configuration.latestClientSecret) {
			requestData.client_secret = plasmoid.configuration.latestClientSecret
		}
		Requests.post({
			url: url,
			data: requestData,
		}, function(err, data, xhr) {
			logger.debug('/device/code Response', data)
			var parsedData = null
			try {
				parsedData = data ? JSON.parse(data) : null
			} catch (e) {
				parsedData = null
			}
			// Check for errors (including HTTP 4xx with JSON body)
			if (err) {
				handleError(err, parsedData)
				return
			}
			if (parsedData && parsedData.error) {
				if (parsedData.error === 'invalid_client' && parsedData.error_description && parsedData.error_description.indexOf('invalid client type') >= 0) {
					useManualCodeFlow = true
					session.error(i18n("Google rejected device login for this client type. Use Browser Login fallback below."))
					return
				}
				handleError(err, parsedData)
				return
			}

			deviceVerificationUrl = parsedData.verification_url || parsedData.verification_uri || ''
			deviceUserCode = parsedData.user_code || ''
			deviceCode = parsedData.device_code || ''
			devicePollIntervalMs = Math.max(5000, Number(parsedData.interval || 5) * 1000)
			deviceCodeExpiresAt = Date.now() + Number(parsedData.expires_in || 0) * 1000
			if (!deviceVerificationUrl || !deviceUserCode || !deviceCode) {
				handleError('Invalid response from /device/code', parsedData)
				resetDeviceAuthState()
				return
			}
			deviceAuthPollTimer.restart()
		})
	}

	function fetchAccessToken(args) {
		if (args && args.authorizationCode) {
			fetchAccessTokenFromManualCode(args.authorizationCode)
			return
		}
		beginLogin()
	}

	function fetchAccessTokenFromManualCode(codeOrUrl) {
		var value = (codeOrUrl || '').trim()
		if (!value) {
			session.error(i18n("Invalid Google Authorization Code"))
			return
		}
		var code = value
		var codePrefix = 'code='
		var codeIndex = value.indexOf(codePrefix)
		if (codeIndex >= 0) {
			var queryPart = value.substring(codeIndex + codePrefix.length)
			var ampIndex = queryPart.indexOf('&')
			if (ampIndex >= 0) {
				queryPart = queryPart.substring(0, ampIndex)
			}
			code = decodeURIComponent(queryPart)
		}
		var requestData = {
			client_id: plasmoid.configuration.latestClientId,
			code: code,
			grant_type: 'authorization_code',
			redirect_uri: 'http://localhost',
		}
		if (plasmoid.configuration.latestClientSecret) {
			requestData.client_secret = plasmoid.configuration.latestClientSecret
		}
		Requests.post({
			url: 'https://oauth2.googleapis.com/token',
			data: requestData,
		}, function(err, data, xhr) {
			var parsedData = null
			try {
				parsedData = data ? JSON.parse(data) : null
			} catch (e) {
				handleError('Error parsing /token data as JSON', null)
				return
			}
			if (err || (parsedData && parsedData.error)) {
				handleError(err, parsedData)
				return
			}
			updateAccessToken(parsedData)
		})
	}

	function pollDeviceAccessToken() {
		if (!deviceCode || Date.now() >= deviceCodeExpiresAt) {
			resetDeviceAuthState()
			session.error(i18n("Google login code expired. Start login again."))
			return
		}
		var url = 'https://oauth2.googleapis.com/token'
		var requestData = {
			client_id: plasmoid.configuration.latestClientId,
			device_code: deviceCode,
			grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
		}
		if (plasmoid.configuration.latestClientSecret) {
			requestData.client_secret = plasmoid.configuration.latestClientSecret
		}
		Requests.post({
			url: url,
			data: requestData,
		}, function(err, data, xhr) {
			logger.debug('/token device flow Response', data)
			var parsedData = null
			try {
				parsedData = data ? JSON.parse(data) : null
			} catch (e) {
				handleError('Error parsing /token data as JSON', null)
				resetDeviceAuthState()
				return
			}
			if (err && !parsedData) {
				handleError(err, null)
				resetDeviceAuthState()
				return
			}
			if (parsedData && parsedData.error) {
				if (parsedData.error === 'authorization_pending') {
					deviceAuthPollTimer.restart()
					return
				}
				if (parsedData.error === 'slow_down') {
					devicePollIntervalMs += 5000
					deviceAuthPollTimer.interval = devicePollIntervalMs
					deviceAuthPollTimer.restart()
					return
				}
				handleError(err, parsedData)
				resetDeviceAuthState()
				return
			}

			// Ready
			updateAccessToken(parsedData)
			resetDeviceAuthState()
		})
	}

	function resetDeviceAuthState() {
		deviceAuthPollTimer.stop()
		deviceVerificationUrl = ''
		deviceUserCode = ''
		deviceCode = ''
		devicePollIntervalMs = 5000
		deviceCodeExpiresAt = 0
	}

	function updateAccessToken(data) {
		plasmoid.configuration.sessionClientId = plasmoid.configuration.latestClientId
		plasmoid.configuration.sessionClientSecret = plasmoid.configuration.latestClientSecret
		plasmoid.configuration.accessToken = data.access_token
		plasmoid.configuration.accessTokenType = data.token_type
		plasmoid.configuration.accessTokenExpiresAt = Date.now() + data.expires_in * 1000
		if (data.refresh_token) {
			plasmoid.configuration.refreshToken = data.refresh_token
		}
		newAccessToken()
	}

	onNewAccessToken: updateData()

	function updateData() {
		updateCalendarList()
		updateTasklistList()
	}

	function updateCalendarList() {
		logger.debug('updateCalendarList')
		logger.debug('accessToken', plasmoid.configuration.accessToken)
		fetchGCalCalendars({
			accessToken: plasmoid.configuration.accessToken,
		}, function(err, data, xhr) {
			// Check for errors
			if (err || data.error) {
				handleError(err, data)
				return
			}
			m_calendarList.value = data.items
		})
	}

	function fetchGCalCalendars(args, callback) {
		var url = 'https://www.googleapis.com/calendar/v3/users/me/calendarList'
		Requests.getJSON({
			url: url,
			headers: {
				"Authorization": "Bearer " + args.accessToken,
			}
		}, function(err, data, xhr) {
			// console.log('fetchGCalCalendars.response', err, data, xhr && xhr.status)
			if (!err && data && data.error) {
				return callback('fetchGCalCalendars error', data, xhr)
			}
			logger.debugJSON('fetchGCalCalendars.response.data', data)
			callback(err, data, xhr)
		})
	}

	function updateTasklistList() {
		logger.debug('updateTasklistList')
		logger.debug('accessToken', plasmoid.configuration.accessToken)
		fetchGoogleTasklistList({
			accessToken: plasmoid.configuration.accessToken,
		}, function(err, data, xhr) {
			// Check for errors
			if (err || data.error) {
				handleError(err, data)
				return
			}
			m_tasklistList.value = data.items
		})
	}

	function fetchGoogleTasklistList(args, callback) {
		var url = 'https://www.googleapis.com/tasks/v1/users/@me/lists'
		Requests.getJSON({
			url: url,
			headers: {
				"Authorization": "Bearer " + args.accessToken,
			}
		}, function(err, data, xhr) {
			console.log('fetchGoogleTasklistList.response', err, data, xhr && xhr.status)
			if (!err && data && data.error) {
				return callback('fetchGoogleTasklistList error', data, xhr)
			}
			logger.debugJSON('fetchGoogleTasklistList.response.data', data)
			callback(err, data, xhr)
		})
	}

	function logout() {
		plasmoid.configuration.sessionClientId = ''
		plasmoid.configuration.sessionClientSecret = ''
		plasmoid.configuration.accessToken = ''
		plasmoid.configuration.accessTokenType = ''
		plasmoid.configuration.accessTokenExpiresAt = 0
		plasmoid.configuration.refreshToken = ''

		// Delete relevant data
		// TODO: only target google calendar data
		// TODO: Make a signal?
		plasmoid.configuration.agendaNewEventLastCalendarId = ''
		calendarList = []
		calendarIdList = []
		tasklistList = []
		tasklistIdList = []
		sessionReset()
	}

	// https://developers.google.com/calendar/v3/errors
	function handleError(err, data) {
		if (data && data.error && data.error_description) {
			var errorMessage = '' + data.error + ' (' + data.error_description + ')'
			session.error(errorMessage)
		} else if (data && data.error && data.error.message && typeof data.error.code !== "undefined") {
			var errorMessage = '' + data.error.message + ' (' + data.error.code + ')'
			session.error(errorMessage)
		} else if (err) {
			session.error(err)
		}
	}
}
