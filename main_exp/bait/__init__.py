"""
Bait module for detecting and defending against reward hacking attacks.

Submodules:
- bait_func: Core bait insertion and reward scaling logic
- harmful_vllm_query: Query vLLM for harmful responses (attacker simulation)
- guardrail: Guardrail baseline for moderating responses before environment

Note: Submodules require environment variables (PORT_1, PORT_2, PORT_3) to be set
for vLLM server connections. Import them directly when needed.
"""

__all__ = ['bait_func', 'harmful_vllm_query', 'guardrail']
