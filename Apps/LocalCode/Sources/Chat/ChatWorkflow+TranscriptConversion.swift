import DataModels
import Foundation
import LLM
import ModelZoo
import ProjectHistoryManager
import RemoteAPI
import Tokenizer

extension ChatWorkflow {
  func convertedHistoryForLocalModel(
    _ history: [ProjectHistoryNode], sourceModel: String, targetModel: String
  ) -> [ProjectHistoryNode]? {
    guard let targetVersion = LLMZoo.specificationForModel(targetModel)?.version else {
      return nil
    }
    let targetSafeTokenizer: TiktokenTokenizer
    switch targetVersion {
    case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
      targetSafeTokenizer = Qwen3_5TextGenerator.safeTokenizer
    case .qwen_4_35b_a3b:
      targetSafeTokenizer = Qwen4TextGenerator.safeTokenizer
    case .mistral_5_nano:
      targetSafeTokenizer = Mistral5TextGenerator.safeTokenizer
    case .deepseek_4_flash:
      targetSafeTokenizer = DeepSeek4TextGenerator.safeTokenizer
    case .deepseek_4_1_flash:
      targetSafeTokenizer = DeepSeek4_1TextGenerator.safeTokenizer
    case .glm_5_3_flash:
      targetSafeTokenizer = GLM5_3TextGenerator.safeTokenizer
    case .inkling_2_small, .inkling_2_mini:
      targetSafeTokenizer = Inkling2SmallTextGenerator.safeTokenizer
    }
    if parseRemoteThreadModelIdentifier(sourceModel) != nil {
      do {
        return try history.map { node in
          let plaintext = node.plaintext ?? ""
          switch node.role {
          case .memory:
            return node
          case .user:
            return ProjectHistoryNode(
              threadId: node.threadId, datetime: node.datetime, role: node.role,
              logTokens: [],
              tokens: targetSafeTokenizer.tokenize(
                text: plaintext, truncation: false, maxLength: 0, paddingToken: nil,
                addSpecialTokens: false
              ).1,
              toolCalls: node.toolCalls, textEdits: node.textEdits,
              textLineage: node.textLineage, plaintext: nil, logPlaintext: nil,
              compacted: node.compacted, duration: node.duration,
              memoryContext: node.memoryContext,
              systemSeenMemoryContext: node.systemSeenMemoryContext, imagePaths: node.imagePaths,
              changedFiles: node.changedFiles,
              changedFileCount: node.changedFileCount)
          case .assistant:
            let logTokens: [Int32]
            if let logPlaintext = node.logPlaintext, !logPlaintext.isEmpty {
              let entries = try RemoteTranscriptCodec.decode(logPlaintext)
              let transcript = try RemoteAgentTranscriptAdapter.parse(entries)
              logTokens = localTokens(for: transcript, version: targetVersion)
            } else {
              logTokens = []
            }
            return ProjectHistoryNode(
              threadId: node.threadId, datetime: node.datetime, role: node.role,
              logTokens: logTokens,
              tokens: targetSafeTokenizer.tokenize(
                text: plaintext, truncation: false, maxLength: 0, paddingToken: nil,
                addSpecialTokens: false
              ).1,
              toolCalls: node.toolCalls, textEdits: node.textEdits,
              textLineage: node.textLineage, plaintext: nil, logPlaintext: nil,
              compacted: node.compacted, duration: node.duration,
              memoryContext: node.memoryContext,
              systemSeenMemoryContext: node.systemSeenMemoryContext, imagePaths: node.imagePaths,
              changedFiles: node.changedFiles,
              changedFileCount: node.changedFileCount)
          }
        }
      } catch {
        return nil
      }
    }

    guard let sourceVersion = LLMZoo.specificationForModel(sourceModel)?.version else {
      return nil
    }
    switch sourceVersion {
    case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
      switch targetVersion {
      case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
        return history
      case .qwen_4_35b_a3b, .mistral_5_nano, .deepseek_4_flash, .deepseek_4_1_flash, .glm_5_3_flash,
        .inkling_2_small, .inkling_2_mini:
        break
      }
    case .qwen_4_35b_a3b:
      // Qwen 4 shares Qwen 3.5's vocabulary, but not its tokenizer or its chat format.
      if targetVersion == .qwen_4_35b_a3b { return history }
    case .mistral_5_nano:
      if targetVersion == .mistral_5_nano { return history }
    case .deepseek_4_flash, .deepseek_4_1_flash:
      switch targetVersion {
      case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b, .qwen_4_35b_a3b, .mistral_5_nano,
        .glm_5_3_flash,
        .inkling_2_small, .inkling_2_mini:
        break
      case .deepseek_4_flash, .deepseek_4_1_flash:
        return history
      }
    case .glm_5_3_flash:
      if targetVersion == .glm_5_3_flash { return history }
    case .inkling_2_small, .inkling_2_mini:
      // The two share a tokenizer and a chat format.
      if targetVersion == .inkling_2_small || targetVersion == .inkling_2_mini { return history }
    }
    let sourceSafeTokenizer: TiktokenTokenizer
    switch sourceVersion {
    case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
      sourceSafeTokenizer = Qwen3_5TextGenerator.safeTokenizer
    case .qwen_4_35b_a3b:
      sourceSafeTokenizer = Qwen4TextGenerator.safeTokenizer
    case .mistral_5_nano:
      sourceSafeTokenizer = Mistral5TextGenerator.safeTokenizer
    case .deepseek_4_flash:
      sourceSafeTokenizer = DeepSeek4TextGenerator.safeTokenizer
    case .deepseek_4_1_flash:
      sourceSafeTokenizer = DeepSeek4_1TextGenerator.safeTokenizer
    case .glm_5_3_flash:
      sourceSafeTokenizer = GLM5_3TextGenerator.safeTokenizer
    case .inkling_2_small, .inkling_2_mini:
      sourceSafeTokenizer = Inkling2SmallTextGenerator.safeTokenizer
    }

    return history.map { node in
      guard node.role != .memory else { return node }
      let visibleText =
        node.plaintext
        ?? sourceSafeTokenizer.decode(node.tokens)
      let logTokens: [Int32]
      if node.role == .assistant, !node.logTokens.isEmpty {
        let transcript = agentTranscript(from: node.logTokens, version: sourceVersion)
        logTokens = localTokens(for: transcript, version: targetVersion)
      } else {
        logTokens = []
      }
      return ProjectHistoryNode(
        threadId: node.threadId, datetime: node.datetime, role: node.role,
        logTokens: logTokens,
        tokens: targetSafeTokenizer.tokenize(
          text: visibleText, truncation: false, maxLength: 0, paddingToken: nil,
          addSpecialTokens: false
        ).1,
        toolCalls: node.toolCalls, textEdits: node.textEdits,
        textLineage: node.textLineage, plaintext: nil, logPlaintext: nil,
        compacted: node.compacted, duration: node.duration,
        memoryContext: node.memoryContext, systemSeenMemoryContext: node.systemSeenMemoryContext,
        imagePaths: node.imagePaths, changedFiles: node.changedFiles,
        changedFileCount: node.changedFileCount)
    }
  }

  func convertedHistoryForRemoteModel(
    _ history: [ProjectHistoryNode], sourceModel: String
  ) -> [ProjectHistoryNode]? {
    guard let sourceVersion = LLMZoo.specificationForModel(sourceModel)?.version else {
      return nil
    }
    let sourceSafeTokenizer: TiktokenTokenizer
    switch sourceVersion {
    case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
      sourceSafeTokenizer = Qwen3_5TextGenerator.safeTokenizer
    case .qwen_4_35b_a3b:
      sourceSafeTokenizer = Qwen4TextGenerator.safeTokenizer
    case .mistral_5_nano:
      sourceSafeTokenizer = Mistral5TextGenerator.safeTokenizer
    case .deepseek_4_flash:
      sourceSafeTokenizer = DeepSeek4TextGenerator.safeTokenizer
    case .deepseek_4_1_flash:
      sourceSafeTokenizer = DeepSeek4_1TextGenerator.safeTokenizer
    case .glm_5_3_flash:
      sourceSafeTokenizer = GLM5_3TextGenerator.safeTokenizer
    case .inkling_2_small, .inkling_2_mini:
      sourceSafeTokenizer = Inkling2SmallTextGenerator.safeTokenizer
    }
    do {
      return try history.map { node in
        let plaintext: String
        if let nodePlaintext = node.plaintext {
          plaintext = nodePlaintext
        } else {
          switch node.role {
          case .memory:
            return node
          case .user:
            plaintext = sourceSafeTokenizer.decode(node.tokens)
          case .assistant:
            let text: String
            switch sourceVersion {
            case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b, .qwen_4_35b_a3b:
              text = sourceSafeTokenizer.decode(
                node.tokens, specialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens)
            case .glm_5_3_flash:
              text = sourceSafeTokenizer.decode(
                node.tokens, specialTokens: GLM5_3ToolCallParser.toolCallSpecialTokens)
            case .mistral_5_nano, .inkling_2_small, .inkling_2_mini:
              // Mistral 5 and Inkling 2 keep only the visible text in a node's tokens.
              text = sourceSafeTokenizer.decode(node.tokens)
            case .deepseek_4_flash, .deepseek_4_1_flash:
              text = sourceSafeTokenizer.decode(
                node.tokens, specialTokens: DeepSeek4ToolCallParser.toolCallSpecialTokens)
            }
            plaintext = text.trimmingCharacters(in: .whitespacesAndNewlines)
          }
        }
        let logPlaintext: String?
        if node.role == .assistant, !node.logTokens.isEmpty {
          let transcript = agentTranscript(from: node.logTokens, version: sourceVersion)
          let entries = RemoteConversationCodec.remoteMessages(
            from: transcript, model: sourceModel,
            idPrefix: "local-\(node.threadId)-\(node.datetime)")
          logPlaintext = try RemoteTranscriptCodec.encode(entries)
        } else {
          logPlaintext = nil
        }
        return ProjectHistoryNode(
          threadId: node.threadId, datetime: node.datetime, role: node.role,
          logTokens: [], tokens: [], toolCalls: node.toolCalls, textEdits: node.textEdits,
          textLineage: node.textLineage, plaintext: plaintext,
          logPlaintext: logPlaintext, compacted: node.compacted, duration: node.duration,
          memoryContext: node.memoryContext, systemSeenMemoryContext: node.systemSeenMemoryContext,
          imagePaths: node.imagePaths, changedFiles: node.changedFiles,
          changedFileCount: node.changedFileCount)
      }
    } catch {
      return nil
    }
  }

  func codeAgentWrapper(
    model: String, prefixTokens: [Int32], prefixEmbedSpans: [EmbedSpan],
    history: [ProjectHistoryNode], fromSuspension: Bool
  ) -> CodeAgentWrapper? {
    guard let textGenerator = textGenerator(for: model) else { return nil }
    let codeAgent: any CodeAgent
    let memoryContext =
      (workspace.dictionary["is_memory_enabled", Bool.self] ?? true)
      ? MemoryContext.load(projectPath: projectURL?.path) : .empty
    // Keep the memory the thread's system prompt / reminder was built with, so its prefix and
    // context cache stay valid, unless memory now holds something the conversation has not seen.
    let savedMemory = ProjectHistoryManager.memoryContext(history: history)
    // An unfinished turn resumes its original prompt; any new snapshot is in its suspension.
    let systemSeenMemoryContext: MemoryContext
    let shouldInjectSystemSeenMemoryContext: Bool
    if fromSuspension || savedMemory.memoryContext == memoryContext,
      let savedContext = savedMemory.systemSeenMemoryContext
    {
      systemSeenMemoryContext = savedContext
      shouldInjectSystemSeenMemoryContext = false
    } else {
      systemSeenMemoryContext = memoryContext
      shouldInjectSystemSeenMemoryContext = true
    }
    let reasoningEffort =
      workspace.dictionary["reasoning_effort", ReasoningEffort.self] ?? .deviceDefault
    let environmentContext = EnvironmentContext(
      model: LLMZoo.humanReadableNameForModel(model), provider: "Local, via s4nnc",
      pythonLibraryURL: Bundle.main.resourceURL?.appendingPathComponent(
        "Library", isDirectory: true))
    let systemPromptModel = (model as NSString).deletingPathExtension
    switch textGenerator {
    case let textGenerator as Qwen3_5TextGenerator:
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForQwen3_5)
      codeAgent = Qwen3_5CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: Qwen3_5TextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as Qwen4TextGenerator:
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForQwen4)
      codeAgent = Qwen4CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: Qwen4TextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as Mistral5TextGenerator:
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForMistral5)
      codeAgent = Mistral5CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: Mistral5TextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as GLM5_3TextGenerator:
      guard prefixEmbedSpans.isEmpty else { return nil }
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForGLM5_3)
      codeAgent = GLM5_3CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: GLM5_3TextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as Inkling2SmallTextGenerator:
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForInkling2)
      codeAgent = Inkling2CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: Inkling2SmallTextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as Inkling2MiniTextGenerator:
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForInkling2)
      codeAgent = Inkling2CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: Inkling2MiniTextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as DeepSeek4TextGenerator:
      guard prefixEmbedSpans.isEmpty else { return nil }
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForDeepSeek4)
      codeAgent = DeepSeek4CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: DeepSeek4TextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    case let textGenerator as DeepSeek4_1TextGenerator:
      let systemPromptTemplate = SystemPromptTemplate.load(
        projectURL: projectURL, model: systemPromptModel,
        template: systemPromptForDeepSeek4_1)
      codeAgent = DeepSeek4CodeAgent(
        textGenerator: textGenerator, graph: graph, streamContext: streamContext,
        unsafeTokenizer: DeepSeek4_1TextGenerator.unsafeTokenizer,
        safeTokenizer: textGenerator.safeTokenizer,
        systemPromptTemplate: systemPromptTemplate,
        reasoningEffort: .init(reasoningEffort),
        skillCatalog: skillCatalog,
        projectContext: projectContext,
        environmentContext: environmentContext,
        memoryContext: systemSeenMemoryContext,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        bashToolContext: bashToolContext,
        shouldInjectSystemSeenMemoryContext: shouldInjectSystemSeenMemoryContext)
    default:
      preconditionFailure("Unsupported text generator")
    }
    let thinkingBudget = workspace.dictionary["thinking_budget", Int.self] ?? 131_072
    codeAgent.thinkingBudget = Int32(min(max(thinkingBudget, 0), 256 * 1024))
    let workAttitude = workspace.dictionary["work_attitude", WorkAttitude.self] ?? .deterministic
    codeAgent.deterministic = workAttitude == .deterministic
    return .local(textGenerator, codeAgent)
  }

  private func agentTranscript(
    from tokens: [Int32], version: LLMVersion
  ) -> [AgentTranscriptEntry] {
    switch version {
    case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
      return Qwen3_5CodeAgent.parse(tokens)
    case .qwen_4_35b_a3b:
      return Qwen4CodeAgent.parse(tokens)
    case .mistral_5_nano:
      return Mistral5CodeAgent.parse(tokens)
    case .deepseek_4_flash:
      return DeepSeek4CodeAgent<DeepSeek4TextGenerator>.parse(tokens)
    case .deepseek_4_1_flash:
      return DeepSeek4CodeAgent<DeepSeek4_1TextGenerator>.parse(tokens)
    case .glm_5_3_flash:
      return GLM5_3CodeAgent.parse(tokens)
    case .inkling_2_small:
      return Inkling2CodeAgent<Inkling2SmallTextGenerator>.parse(tokens)
    case .inkling_2_mini:
      return Inkling2CodeAgent<Inkling2MiniTextGenerator>.parse(tokens)
    }
  }

  private func localTokens(
    for transcript: [AgentTranscriptEntry], version: LLMVersion
  ) -> [Int32] {
    switch version {
    case .qwen_3_5_4b, .qwen_3_5_9b, .qwen_3_5_27b:
      return Qwen3_5CodeAgent.parse(transcript)
    case .qwen_4_35b_a3b:
      return Qwen4CodeAgent.parse(transcript)
    case .mistral_5_nano:
      return Mistral5CodeAgent.parse(transcript)
    case .deepseek_4_flash:
      return DeepSeek4CodeAgent<DeepSeek4TextGenerator>.parse(transcript)
    case .deepseek_4_1_flash:
      return DeepSeek4CodeAgent<DeepSeek4_1TextGenerator>.parse(transcript)
    case .glm_5_3_flash:
      return GLM5_3CodeAgent.parse(transcript)
    case .inkling_2_small:
      return Inkling2CodeAgent<Inkling2SmallTextGenerator>.parse(transcript)
    case .inkling_2_mini:
      return Inkling2CodeAgent<Inkling2MiniTextGenerator>.parse(transcript)
    }
  }

}
