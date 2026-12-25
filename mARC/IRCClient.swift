//
//  IRCClient.swift
//  mARC
//
//  Created by LN on 27/12/2025.
//

import Foundation
import Network
import Combine

@MainActor
class IRCClient: ObservableObject {
    private static let maximumBufferedLineLength = 65_536
    private static let maximumStoredMessages = 1_000
    
    @Published var isConnected = false
    @Published var isConnecting = false
    @Published var messages: [IRCMessage] = []
    @Published var nickname = ""
    @Published var channels: [Channel] = []
    @Published var activeChannel: Channel?
    @Published var saslUsername: String = ""
    @Published var saslPassword: String = ""
    
    var useSASL: Bool { !saslUsername.isEmpty && !saslPassword.isEmpty }

    
    private var connection: NWConnection?
    private var buffer = Data()
    
    func connect(host: String, port: UInt16, useSSL: Bool = false, nickname: String, saslUsername: String, saslPassword: String) {
        guard !isConnecting && !isConnected else { return }
        
        let hasSASLUsername = !saslUsername.isEmpty
        let hasSASLPassword = !saslPassword.isEmpty
        guard hasSASLUsername == hasSASLPassword else {
            addSystemMessage("Both SASL username and password are required.")
            return
        }
        guard !hasSASLUsername || useSSL else {
            addSystemMessage("SASL requires SSL/TLS. Enable SSL before connecting.")
            return
        }
        guard port > 0, let portEndpoint = NWEndpoint.Port(rawValue: port) else {
            addSystemMessage("Invalid port.")
            return
        }

        self.nickname = nickname
        self.saslPassword = saslPassword
        self.saslUsername = saslUsername
        buffer.removeAll()
        isConnecting = true
        appendMessage(parseIRCMessage("Connecting to \(host):\(port)..."))
        
        let hostEndpoint = NWEndpoint.Host(host)
        let parameters: NWParameters
        if useSSL {
            parameters = NWParameters(tls: .init())
        } else {
            parameters = .tcp
        }
        
        connection = NWConnection(host: hostEndpoint, port: portEndpoint, using: parameters)
        
        connection?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleStateChange(state)
            }
        }
        
        connection?.start(queue: .global())
    }
    
    private func handleStateChange(_ state: NWConnection.State) {
        switch state {
        case .ready:
            isConnecting = false
            isConnected = true
            appendMessage(parseIRCMessage("Connected! Registering as \(nickname)..."))
            startReceiving()
            register()
            
        case .waiting(let error):
            appendMessage(parseIRCMessage("Waiting: \(error.localizedDescription)"))
            
        case .failed(let error):
            isConnecting = false
            isConnected = false
            buffer.removeAll()
            clearSASLCredentials()
            appendMessage(parseIRCMessage("Connection Failed: \(error.localizedDescription)"))
            
        case .cancelled:
            isConnected = false
            isConnecting = false
            buffer.removeAll()
            clearSASLCredentials()
            appendMessage(parseIRCMessage("Disconnected"))
            
        default:
            break
        }
    }
    
    private func startReceiving() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumBufferedLineLength) { [weak self] content, _, isComplete, error in
            if let data = content {
                Task { @MainActor in
                    self?.handleReceivedData(data)
                }
            }
            
            if error == nil && !isComplete {
                self?.startReceiving()
            }
        }
    }
    
    private func handleReceivedData(_ data: Data) {
        buffer.append(data)
        
        while let lineEnd = buffer.firstIndex(of: 0x0A) {
            let lineLength = buffer.distance(from: buffer.startIndex, to: lineEnd)
            guard lineLength <= Self.maximumBufferedLineLength else {
                disconnectWithError("Disconnected: IRC line exceeded \(Self.maximumBufferedLineLength) bytes.")
                return
            }

            var lineData = buffer[..<lineEnd]
            buffer = Data(buffer[buffer.index(after: lineEnd)...])
            
            if let last = lineData.last, last == 0x0D {
                lineData = lineData.dropLast()
            }
            
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                handleLine(line)
            }
        }

        guard buffer.count <= Self.maximumBufferedLineLength else {
            disconnectWithError("Disconnected: IRC line exceeded \(Self.maximumBufferedLineLength) bytes.")
            return
        }
    }
    
    @discardableResult
    func sendRaw(_ message: String) -> Bool {
        guard isConnected else { return false }
        guard !message.contains("\r"), !message.contains("\n") else {
            addSystemMessage("Message not sent: newline characters are not allowed.")
            return false
        }
        
        let data = (message + "\r\n").data(using: .utf8)!
        
        connection?.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error = error else { return }
            Task { @MainActor in
                self?.addSystemMessage("Send error: \(error.localizedDescription)")
            }
        })
        return true
    }
    
    func disconnect() {
        connection?.cancel()
        connection = nil
        isConnecting = false
        isConnected = false
        buffer.removeAll()
        clearSASLCredentials()
        messages.removeAll()
        channels.removeAll()
        selectChannel(nil)
    }
    
    private func disconnectWithError(_ message: String) {
        disconnect()
        addSystemMessage(message)
    }

    private func clearSASLCredentials() {
        saslUsername = ""
        saslPassword = ""
    }

    func register() {
            if useSASL {
                sendRaw("CAP REQ :sasl")
            } else {
                sendRaw("NICK \(nickname)")
                sendRaw("USER \(nickname) 0 * :mARC User")
            }
    }
    
    private func handleLine(_ line: String){
        let msg = parseIRCMessage(line)
        
        if line.hasPrefix("PING") {
            let param = msg.params.first ?? ""
            sendRaw("PONG :\(param)")
        }
        
        routeMessage(msg)
    }

    private func appendMessage(_ message: IRCMessage) {
        messages.append(message)
        if messages.count > Self.maximumStoredMessages {
            messages.removeFirst(messages.count - Self.maximumStoredMessages)
        }
    }

    private func addSystemMessage(_ text: String) {
        let msg = IRCMessage(raw: text, prefix: nil, command: "SYSTEM", params: [text])
        appendMessage(msg)
    }
    
    
    private func routeMessage(_ msg: IRCMessage) {
        switch msg.command {
        case "JOIN":

                    let channelName = msg.params.first ?? ""
                    if msg.nick == nickname {
                        let channel = Channel(name: channelName)
                        channel.appendMessage(msg)
                        channels.append(channel)
                        activeChannel = channel
                    }else if let channel = findChannel(channelName){
                        channel.appendMessage(msg)
                        if let nick = msg.nick, !channel.users.contains(ChannelUser(nick: nick)){
                            channel.users.append(ChannelUser(nick: nick))
                        }
                    }
        case "PART":
            let channelName = msg.params.first ?? ""
            if msg.nick == nickname {
                channels.removeAll { $0.name == channelName }
                if activeChannel?.name == channelName {
                    activeChannel = channels.first
                }
            } else if let channel = findChannel(channelName) {
                channel.appendMessage(msg)
                if let nick = msg.nick {
                    channel.users.removeAll { $0.nick == nick }
                }
            }
        case "PRIVMSG":
            let target = msg.params.first ?? ""
                if target.hasPrefix("#") || target.hasPrefix("&") {
                    if let channel = findChannel(target) {
                        channel.appendMessage(msg)
                        if activeChannel != channel {
                            channel.unreadCount += 1
                        }
                    }
                } else {
                    let nick = msg.nick ?? "unknown"
                    if let pm = findChannel(nick) {
                        pm.appendMessage(msg)
                        if activeChannel != pm {
                            pm.unreadCount += 1
                        }
                    } else {
                        let pm = Channel(name: nick)
                        pm.appendMessage(msg)
                        pm.unreadCount = 1
                        channels.append(pm)
                    }
                }
        case "QUIT":
            if let nick = msg.nick {
                   for channel in channels {
                       if channel.users.contains(where: { $0.nick == nick }) {
                           channel.appendMessage(msg)
                           channel.users.removeAll { $0.nick == nick }
                       }
                   }
               }
        case "353":
            if msg.params.count >= 4 {
                    let channelName = msg.params[2]
                    let names = msg.params[3].split(separator: " ").map(String.init)
                    if let channel = findChannel(channelName) {
                        for name in names {
                            var nick = name
                            var isOp = false
                            var isVoice = false
                            
                            if nick.hasPrefix("@") {
                                isOp = true
                                nick = String(nick.dropFirst())
                            } else if nick.hasPrefix("+") {
                                isVoice = true
                                nick = String(nick.dropFirst())
                            }
                            
                            if !channel.users.contains(where: { $0.nick == nick }) {
                                channel.users.append(ChannelUser(nick: nick, isOp: isOp, isVoice: isVoice))
                            }
                        }
                        channel.sortUsers()
                    }
                }
        case "366":
            appendMessage(msg)
        case "332":
            if msg.params.count >= 2 {
                let channelName = msg.params[1]
                let topic = msg.params.count > 2 ? msg.params[2] : ""
                if let channel = findChannel(channelName) {
                    channel.topic = topic
                }
            }

        case "TOPIC":
            let channelName = msg.params.first ?? ""
            let topic = msg.params.count > 1 ? msg.params[1] : ""
            if let channel = findChannel(channelName) {
                channel.topic = topic
                channel.appendMessage(msg)
            }
        case "NICK":
            let oldNick = msg.nick ?? ""
            let newNick = msg.params.first ?? ""
            
            if oldNick == nickname {
                nickname = newNick
            }
            
            for channel in channels {
                if let index = channel.users.firstIndex(where: { $0.nick == oldNick }) {
                    channel.users[index].nick = newNick
                    channel.appendMessage(msg)
                    channel.sortUsers()
                }
            }
        case "MODE":
            guard msg.params.count >= 2 else {
                appendMessage(msg)
                return
            }
            
            let target = msg.params[0]
                        if target.hasPrefix("#") || target.hasPrefix("&") {
                if let channel = findChannel(target) {
                    channel.appendMessage(msg)
                    
                    let modes = msg.params[1]
                    var modeTargets = Array(msg.params.dropFirst(2))
                    var adding = true
                    
                    for char in modes {
                        switch char {
                        case "+":
                            adding = true
                        case "-":
                            adding = false
                        case "o":
                            if let nick = modeTargets.first {
                                modeTargets.removeFirst()
                                if let index = channel.users.firstIndex(where: { $0.nick == nick }) {
                                    channel.users[index].isOp = adding
                                    channel.sortUsers()
                                }
                            }
                        case "v":
                            if let nick = modeTargets.first {
                                modeTargets.removeFirst()
                                if let index = channel.users.firstIndex(where: { $0.nick == nick }) {
                                    channel.users[index].isVoice = adding
                                    channel.sortUsers()
                                }
                            }
                        default:
                            break
                        }
                    }
                }
            } else {
                appendMessage(msg)
            }
        case "KICK":
            guard msg.params.count >= 2 else { return }
            let channelName = msg.params[0]
            let kickedNick = msg.params[1]
            let reason = msg.params.count > 2 ? msg.params[2] : "No reason"
            
            if kickedNick == nickname {
                if let channel = findChannel(channelName) {
                    channel.appendMessage(msg)
                }
                channels.removeAll { $0.name == channelName }
                if activeChannel?.name == channelName {
                    activeChannel = channels.first
                }
                addSystemMessage("You were kicked from \(channelName) by \(msg.nick ?? "someone"): \(reason)")
            } else if let channel = findChannel(channelName) {
                channel.appendMessage(msg)
                channel.users.removeAll { $0.nick == kickedNick }
            }
        case "CAP":
            if msg.raw.lowercased().contains("ack") && msg.raw.lowercased().contains("sasl") {
                addSystemMessage("SASL supported, authenticating...")
                sendRaw("AUTHENTICATE PLAIN")
            } else if msg.raw.lowercased().contains("nak") {
                disconnectWithError("SASL is not supported by the server. Disconnected.")
            }

        case "AUTHENTICATE":
            if msg.params.first == "+" {
                let authString = "\(saslUsername)\u{0}\(saslUsername)\u{0}\(saslPassword)"
                let base64 = Data(authString.utf8).base64EncodedString()
                sendRaw("AUTHENTICATE \(base64)")
            }

        case "903":
            addSystemMessage("SASL authentication successful!")
            sendRaw("CAP END")
            sendRaw("NICK \(nickname)")
            sendRaw("USER \(nickname) 0 * :mARC User")

        case "904", "905":
            disconnectWithError("SASL authentication failed. Disconnected.")
        case "451":
            disconnectWithError("SASL is not supported by the server. Disconnected.")
        default:
            appendMessage(msg)
            
        }
    }
    private func findChannel(_ name: String) -> Channel? {
        channels.first { $0.name.lowercased() == name.lowercased() }
    }
    
    func openPrivateMessage(with nick: String) {
        if let existing = findChannel(nick) {
            activeChannel = existing
        } else {
            let pm = Channel(name: nick)
            channels.append(pm)
            activeChannel = pm
        }
    }
    
    func selectChannel(_ channel: Channel?) {
        activeChannel = channel
        channel?.unreadCount = 0
    }
    func partChannel(_ name: String) {
        sendRaw("PART \(name)")
    }

    func closePrivateMessage(_ channel: Channel) {
        channels.removeAll { $0.id == channel.id }
        if activeChannel?.id == channel.id {
            activeChannel = channels.first
        }
    }
    
}
