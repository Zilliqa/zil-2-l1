import 'package:material_ui/material_ui.dart';

import '../models/claim_step.dart';
import '../services/claim_flow_service.dart';
import 'claim_shared_widgets.dart';
import 'claim_step_content.dart';
import 'claim_theme.dart';
import 'version_line.dart';

class ClaimWizard extends StatelessWidget {
  const ClaimWizard({required this.flow, this.backendVersionLookup = lookUpRelayerVersion, super.key});

  final ClaimFlowService flow;

  /// The backend version's lookup (replaced in tests).
  final VersionLookup backendVersionLookup;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 48),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1120),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              PortalHeader(
                trailing: TextButton.icon(
                  onPressed: flow.returnToOverview,
                  icon: const Icon(Icons.arrow_back_rounded, size: 18),
                  label: const Text('Back to overview'),
                ),
              ),
              const SizedBox(height: 48),
              Text(
                'Start your claim',
                style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.7,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Complete each step to review the information and see how to proceed.',
                style: TextStyle(
                  color: ClaimColors.mutedInk,
                  fontSize: 16,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 28),
              Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: ClaimColors.rule),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x08121211),
                      blurRadius: 24,
                      offset: Offset(0, 8),
                    ),
                  ],
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth < 700) {
                      return _CompactStepper(flow: flow);
                    }
                    return SizedBox(
                      height: flow.currentStep == ClaimStep.instructions.index
                          ? 1000
                          : flow.currentStep == ClaimStep.confirmation.index && flow.proofPaid
                          ? 900 // room for the paid proof's notice
                          : flow.currentStep == ClaimStep.userInputs.index ||
                                flow.currentStep == ClaimStep.confirmation.index
                          ? 820
                          : flow.currentStep == ClaimStep.linkWallet.index
                          ? 780 // room for the recommended wallets
                          : 650,
                      child: Stepper(
                        type: StepperType.horizontal,
                        currentStep: flow.currentStep,
                        onStepContinue: flow.continueFlow,
                        onStepCancel: flow.goBack,
                        onStepTapped: flow.goToStep,
                        controlsBuilder: (context, details) => _StepperControls(
                          flow: flow,
                          onContinue: details.onStepContinue,
                          onBack: details.onStepCancel,
                        ),
                        steps: [
                          for (
                            var index = 0;
                            index < ClaimStep.values.length;
                            index++
                          )
                            Step(
                              title: Text(
                                ClaimStep.values[index].title,
                                style: const TextStyle(fontSize: 11),
                              ),
                              isActive: index <= flow.currentStep,
                              state: index < flow.currentStep
                                  ? StepState.complete
                                  : StepState.indexed,
                              content: ClaimStepContent(
                                step: index,
                                flow: flow,
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 18),
              const Center(
                child: Text(
                  'Verify the destination before signing a transaction.',
                  style: TextStyle(color: ClaimColors.mutedInk, fontSize: 12),
                ),
              ),
              const SizedBox(height: 6),
              Center(child: VersionLine(backendVersionLookup: backendVersionLookup)),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactStepper extends StatelessWidget {
  const _CompactStepper({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              for (var index = 0; index < ClaimStep.values.length; index++) ...[
                Expanded(
                  child: InkWell(
                    onTap: index <= flow.currentStep
                        ? () => flow.goToStep(index)
                        : null,
                    borderRadius: BorderRadius.circular(8),
                    child: Column(
                      children: [
                        CircleAvatar(
                          radius: 15,
                          backgroundColor: index <= flow.currentStep
                              ? ClaimColors.brand
                              : ClaimColors.rule,
                          child: Text(
                            '${index + 1}',
                            style: TextStyle(
                              color: index <= flow.currentStep
                                  ? Colors.white
                                  : ClaimColors.mutedInk,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(height: 7),
                        Text(
                          ClaimStep.values[index].title,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: index <= flow.currentStep
                                ? ClaimColors.brand
                                : ClaimColors.mutedInk,
                            fontSize: 10,
                            fontWeight: index == flow.currentStep
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (index < ClaimStep.last)
                  Container(
                    width: 10,
                    height: 1,
                    margin: const EdgeInsets.only(bottom: 24),
                    color: index < flow.currentStep
                        ? ClaimColors.brand
                        : ClaimColors.rule,
                  ),
              ],
            ],
          ),
          const Divider(height: 32, color: ClaimColors.rule),
          ClaimStepContent(step: flow.currentStep, flow: flow),
          _StepperControls(
            flow: flow,
            onContinue: flow.continueFlow,
            onBack: flow.goBack,
          ),
        ],
      ),
    );
  }
}

class _StepperControls extends StatelessWidget {
  const _StepperControls({
    required this.flow,
    required this.onContinue,
    required this.onBack,
  });

  final ClaimFlowService flow;
  final VoidCallback? onContinue;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 28, bottom: 8),
      child: Row(
        children: [
          FilledButton(
            onPressed: flow.canContinue ? onContinue : null,
            child: Text(flow.isLastStep ? 'Finish' : 'Continue'),
          ),
          if (flow.currentStep > ClaimStep.first) ...[
            const SizedBox(width: 12),
            TextButton(onPressed: onBack, child: const Text('Back')),
          ],
        ],
      ),
    );
  }
}
