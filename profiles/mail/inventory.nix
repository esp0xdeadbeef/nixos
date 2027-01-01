{
  # Every hosted mailbox set across the fleet (client discovery).
  hostedMailboxSets = [
    "mailbox-011"
    "mailbox-005"
    "mailbox-006"
    "mailbox-007"
    "mailbox-008"
    "mailbox-009"
    "mailbox-010"
    "mailbox-004"
    "mailbox-001"
    "mailbox-002"
    "mailbox-003"
  ];

  # Sets served by the edge mail host (s-gamma). The cluster sets below are
  # served by the k3s mail workload and must not be materialised on s-gamma.
  edgeMailboxSets = [
    "mailbox-011"
    "mailbox-005"
    "mailbox-006"
    "mailbox-007"
    "mailbox-008"
    "mailbox-009"
    "mailbox-010"
    "mailbox-004"
  ];

  # Sets served by the k3s mail workload (fake-prod/preprod/testing).
  clusterMailboxSets = [
    "mailbox-001"
    "mailbox-002"
    "mailbox-003"
  ];

  hostedMailAccounts = [
    "mail-account-001"
    "mail-account-002"
    "mail-account-003"
    "mail-account-004"
    "mail-account-005"
    "mail-account-006"
    "mail-account-s-agents"
    "mail-account-s-sigma"
    "mail-account-s-tau"
  ];
}
