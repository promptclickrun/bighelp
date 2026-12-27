import { listAgentIds, resolveDefaultAgentId } from "openclaw/plugin-sdk/agent-scope-runtime";
import { getGatewayRequestAuthorityV1 } from "openclaw/plugin-sdk/gateway-request-authority";
import { readRecentUserAssistantTextForSession } from "openclaw/plugin-sdk/session-store-runtime";
import { register } from "./runtime.mjs";

export default {
  id: "bighelp",
  name: "Bighelp",
  register(api) {
    register(api, {
      listAgentIds, resolveDefaultAgentId,
      authority: getGatewayRequestAuthorityV1,
      history: readRecentUserAssistantTextForSession,
    });
  },
};
